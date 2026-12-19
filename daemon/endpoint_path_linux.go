//go:build linux

package main

import (
	"context"
	"errors"
	"fmt"
	"net"
	"net/netip"
	"syscall"
	"time"

	"github.com/sagernet/netlink"
	"golang.org/x/sys/unix"
)

func checkTUNReplacement(current, candidate netip.Addr, iface string, appIPv6 bool) error {
	err := validateEndpointPhysicalRoute(candidate, iface)
	if err == nil || current == candidate || !candidate.Is6() || appIPv6 ||
		!(errors.Is(err, unix.ENETUNREACH) || errors.Is(err, unix.EHOSTUNREACH)) {
		return err
	}
	// With application IPv6 disabled, the current TUN deliberately rejects
	// every IPv6 destination except its existing transport. A bound lookup
	// alone cannot distinguish that rule from a missing physical route.
	link, e := net.InterfaceByName(iface)
	if e != nil {
		return e
	}
	reader, e := newTUNReader()
	if e != nil {
		return e
	}
	defer reader.Close()
	possible, e := possibleIPv6Transport(reader, candidate, link.Index)
	if e != nil {
		return e
	}
	if !possible {
		return err
	}
	return nil
}

// Inspect all tables only to rule out an absent path. A foreign policy
// may select a table other than main. The supervisor must still obtain a
// real bound route once the current IPv6 prohibition has been removed.
func possibleIPv6Transport(reader tunResourceReader, ip netip.Addr, index int) (bool, error) {
	addrs, err := reader.AddrList(nil, unix.AF_INET6)
	if err != nil {
		return false, err
	}
	var source bool
	for _, a := range addrs {
		if a.LinkIndex == index && a.IPNet != nil && a.Flags&(unix.IFA_F_TENTATIVE|unix.IFA_F_DADFAILED) == 0 &&
			(a.IP.IsGlobalUnicast() || ip.IsLinkLocalUnicast() && a.IP.IsLinkLocalUnicast()) {
			source = true
			break
		}
	}
	if !source {
		return false, nil
	}
	routes, err := reader.RouteListFiltered(unix.AF_INET6, &netlink.Route{Table: unix.RT_TABLE_UNSPEC}, netlink.RT_FILTER_TABLE)
	if err != nil {
		return false, err
	}
	for _, r := range routes {
		if r.Table == linuxTUNTable || r.Type != unix.RTN_UNICAST || r.Dst != nil && !r.Dst.Contains(ip.AsSlice()) {
			continue
		}
		// A separate nexthop object may omit the output interface.
		if r.LinkIndex == index || r.LinkIndex == 0 && len(r.MultiPath) == 0 {
			return true, nil
		}
		for _, next := range r.MultiPath {
			if next != nil && next.LinkIndex == index {
				return true, nil
			}
		}
	}
	return false, nil
}

// UDP connect performs a local routing lookup without sending a datagram.
// The supervisor always repeats it after teardown and before starting a core.
func validateEndpointPhysicalRoute(ip netip.Addr, iface string) error {
	if !ip.IsValid() || iface == "" || iface == "velum0" {
		return fmt.Errorf("invalid physical endpoint path: %v via %q", ip, iface)
	}
	link, err := net.InterfaceByName(iface)
	if err != nil {
		return err
	}
	if link.Flags&net.FlagUp == 0 || (link.Flags&net.FlagLoopback != 0) != ip.IsLoopback() {
		return fmt.Errorf("endpoint %s is incompatible with interface %s", ip, iface)
	}
	ctx, cancel := context.WithTimeout(context.Background(), time.Second)
	defer cancel()
	dialer := net.Dialer{Control: func(_, _ string, c syscall.RawConn) error {
		var optionErr error
		e := c.Control(func(fd uintptr) {
			optionErr = unix.SetsockoptString(int(fd), unix.SOL_SOCKET, unix.SO_BINDTODEVICE, iface)
		})
		if e != nil {
			return e
		}
		return optionErr
	}}
	conn, e := dialer.DialContext(ctx, "udp", net.JoinHostPort(ip.String(), "9"))
	if e != nil {
		return fmt.Errorf("Нет безопасного физического маршрута к endpoint %s через %s: %w", ip, iface, e)
	}
	defer conn.Close()
	source, ok := conn.LocalAddr().(*net.UDPAddr)
	if !ok {
		return errors.New("unknown endpoint socket address")
	}
	selected, ok := netip.AddrFromSlice(source.IP)
	if !ok {
		return errors.New("invalid endpoint source address")
	}
	addresses, e := link.Addrs()
	if e != nil {
		return e
	}
	for _, a := range addresses {
		p, e := netip.ParsePrefix(a.String())
		if e == nil && p.Addr().Unmap() == selected.Unmap() {
			return nil
		}
	}
	return fmt.Errorf("endpoint source %s does not belong to physical interface %s", selected, iface)
}
