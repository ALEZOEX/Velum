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
	addresses, e := reader.AddrList(nil, unix.AF_INET6)
	if e != nil {
		return e
	}
	routes, e := tunDump("route", unix.AF_INET6)
	if e != nil {
		return e
	}
	rules, e := tunDump("rule", unix.AF_INET6)
	if e != nil {
		return e
	}
	if !hasMainIPv6Transport(candidate, link.Index, addresses, routes, rules) {
		return err
	}
	return nil
}

// The replacement will install a UID 0 lookup in main with a terminal
// unreachable rule. Only infer a path for a simple, unambiguous IPv6
// route. The supervisor still repeats the actual bound kernel lookup.
func hasMainIPv6Transport(ip netip.Addr, index int, addresses []netlink.Addr, routes, rules []tunObject) bool {
	sources := map[netip.Addr]bool{}
	for _, a := range addresses {
		if a.LinkIndex != index || a.IPNet == nil || a.Flags&(unix.IFA_F_TENTATIVE|unix.IFA_F_DADFAILED) != 0 {
			continue
		}
		source, ok := netip.AddrFromSlice(a.IP)
		if ok && source.Is6() && !source.Is4In6() && (source.IsGlobalUnicast() || ip.IsLinkLocalUnicast() && source.IsLinkLocalUnicast()) {
			sources[source] = true
		}
	}
	if index <= 0 || len(sources) == 0 || !ip.Is6() || ip.Is4In6() {
		return false
	}

	matching := map[uint32]bool{}
	bestBits, bestMetric, usable := -1, uint32(0), false
	for _, r := range routes {
		a, err := tunAttrs(r.Wire)
		if err != nil || r.Kind != "route" || r.Wire[0] != unix.AF_INET6 {
			return false
		}
		bits := int(r.Wire[1])
		if bits != 0 {
			dst, ok := netip.AddrFromSlice(a[unix.RTA_DST])
			if !ok || !dst.Is6() || bits > 128 {
				return false
			}
			if !netip.PrefixFrom(dst, bits).Contains(ip) {
				continue
			}
		}
		table := endpointTable(r.Wire, a)
		if table == unix.RT_TABLE_UNSPEC {
			return false
		}
		matching[table] = true
		if table != unix.RT_TABLE_MAIN {
			continue
		}
		// A source-specific or TOS-specific route may have different
		// precedence from the ordinary longest-prefix/metric ordering.
		if r.Wire[2] != 0 || r.Wire[3] != 0 || a[unix.RTA_SRC] != nil {
			return false
		}
		if raw, ok := a[unix.RTA_PRIORITY]; ok && len(raw) != 4 {
			return false
		}
		metric := tunValue(a, unix.RTA_PRIORITY)
		if bits < bestBits || bits == bestBits && metric > bestMetric {
			continue
		}
		if bits == bestBits && metric == bestMetric {
			usable = false // A tied route needs kernel nexthop selection.
			continue
		}
		bestBits, bestMetric = bits, metric
		usable = simpleIPv6Route(r.Wire, a, index, sources)
	}
	if !usable {
		return false
	}

	// Do not attribute a denial to Velum if an earlier policy can select
	// a matching route or terminate the lookup. Empty tables are harmless.
	barrier := false
	for _, r := range rules {
		a, err := tunAttrs(r.Wire)
		if err != nil || r.Kind != "rule" || r.Wire[0] != unix.AF_INET6 {
			return false
		}
		if raw, ok := a[unix.FRA_PRIORITY]; ok && len(raw) != 4 {
			return false
		}
		priority := tunValue(a, unix.FRA_PRIORITY)
		if priority == linuxTUNRuleStart+1 {
			mark := tunValue(a, unix.FRA_FWMARK)
			if barrier || mark == 0 || !r.marked(mark) || r.Wire[7] != unix.FR_ACT_UNREACHABLE ||
				r.Wire[1] != 0 || r.Wire[2] != 0 {
				return false
			}
			barrier = true
		}
		if priority >= linuxTUNRuleStart {
			continue
		}
		table := endpointTable(r.Wire, a)
		if r.Wire[7] != unix.FR_ACT_TO_TBL || table == unix.RT_TABLE_UNSPEC || matching[table] {
			return false
		}
	}
	return barrier
}

// RTA_TABLE and FRA_TABLE share an ID and override the one-byte header.
func endpointTable(wire []byte, attrs map[uint16][]byte) uint32 {
	if _, ok := attrs[unix.RTA_TABLE]; ok {
		return tunValue(attrs, unix.RTA_TABLE)
	}
	return uint32(wire[4])
}

func simpleIPv6Route(wire []byte, attrs map[uint16][]byte, index int, sources map[netip.Addr]bool) bool {
	if wire[7] != unix.RTN_UNICAST || tunValue(attrs, unix.RTA_OIF) != uint32(index) ||
		tunEndian.Uint32(wire[8:12])&(unix.RTNH_F_DEAD|unix.RTNH_F_LINKDOWN|unix.RTM_F_CLONED) != 0 {
		return false
	}
	for key, value := range attrs {
		switch key {
		case unix.RTA_PREFSRC:
			source, ok := netip.AddrFromSlice(value)
			if !ok || !sources[source] {
				return false
			}
		case unix.RTA_DST, unix.RTA_OIF, unix.RTA_GATEWAY, unix.RTA_PRIORITY, unix.RTA_TABLE,
			unix.RTA_METRICS, unix.RTA_CACHEINFO, unix.RTA_PREF, unix.RTA_EXPIRES, unix.RTA_PAD:
		default:
			return false // Includes multipath and separate nexthop objects.
		}
	}
	return true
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
