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
	if err != nil && (current == candidate || !candidate.Is6() || appIPv6 ||
		!(errors.Is(err, unix.ENETUNREACH) || errors.Is(err, unix.EHOSTUNREACH))) {
		return err
	}
	family := int(endpointFamily(candidate))
	routes, e := tunDump("route", family)
	if e != nil {
		return e
	}
	rules, e := tunDump("rule", family)
	if e != nil {
		return e
	}
	active, e := activeTUNJournal()
	if e != nil {
		return e
	}
	link, e := net.InterfaceByName(iface)
	if e != nil {
		return e
	}
	if err == nil {
		// The existing UID 0 pin and early main lookup can hide a denial
		// which the supervisor would hit before installing the next pin.
		if !endpointPolicy(candidate, link.Index, nil, routes, rules, active) {
			return fmt.Errorf("Не удалось подтвердить физический маршрут к %s после снятия правил TUN", candidate)
		}
		return nil
	}
	// With application IPv6 disabled, the current TUN deliberately rejects
	// every IPv6 destination except its existing transport. A bound lookup
	// alone cannot distinguish that rule from a missing physical route.
	reader, e := newTUNReader()
	if e != nil {
		return e
	}
	defer reader.Close()
	addresses, e := reader.AddrList(nil, unix.AF_INET6)
	if e != nil {
		return e
	}
	if !hasMainIPv6Transport(candidate, link.Index, addresses, routes, rules, active) {
		return err
	}
	return nil
}

func endpointFamily(ip netip.Addr) byte {
	if ip.Is6() {
		return unix.AF_INET6
	}
	return unix.AF_INET
}

// RTA_DST and FRA_DST use the same attribute number and prefix length.
func endpointDestination(ip netip.Addr, wire []byte, attrs map[uint16][]byte) (matches, valid bool) {
	if wire[0] != endpointFamily(ip) {
		return false, false
	}
	if wire[1] == 0 {
		return true, true
	}
	dst, ok := netip.AddrFromSlice(attrs[unix.RTA_DST])
	if !ok || dst.BitLen() != ip.BitLen() || int(wire[1]) > ip.BitLen() {
		return false, false
	}
	return netip.PrefixFrom(dst, int(wire[1])).Contains(ip), true
}

// The replacement will install a UID 0 lookup in main with a terminal
// unreachable rule. Only infer a path for a simple, unambiguous IPv6
// route. The supervisor still repeats the actual bound kernel lookup.
func hasMainIPv6Transport(ip netip.Addr, index int, addresses []netlink.Addr, routes, rules []tunObject, active *tunJournal) bool {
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
	return endpointPolicy(ip, index, sources, routes, rules, active)
}

// A successful bound probe already verified the physical source (sources
// is nil). In that case the prefix length is only needed to prove that a
// suppress_prefixlength rule permits the route. Otherwise the route must
// also be unambiguous and usable with one of the supplied uplink addresses.
func endpointPolicy(ip netip.Addr, index int, sources map[netip.Addr]bool, routes, rules []tunObject, active *tunJournal) bool {
	bound := sources == nil
	matching := map[uint32]int{} // Matching tables, plus the proven main prefix length.
	bestBits, bestMetric, usable := -1, uint32(0), false
	uncertain := false
	for _, r := range routes {
		a, err := tunAttrs(r.Wire)
		if err != nil || r.Kind != "route" {
			return false
		}
		match, valid := endpointDestination(ip, r.Wire, a)
		if !valid {
			return false
		}
		if !match {
			continue
		}
		bits := int(r.Wire[1])
		table := endpointTable(r.Wire, a)
		if table == unix.RT_TABLE_UNSPEC {
			return false
		}
		matching[table] = 0
		if table != unix.RT_TABLE_MAIN {
			continue
		}
		// A source-specific or TOS-specific route may have different
		// precedence from the ordinary longest-prefix/metric ordering.
		if r.Wire[2] != 0 || r.Wire[3] != 0 || a[unix.RTA_SRC] != nil {
			uncertain = true
			continue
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
		usable = simpleEndpointRoute(r.Wire, a, index, sources)
	}
	if usable && !uncertain {
		matching[unix.RT_TABLE_MAIN] = bestBits
	} else if !bound {
		return false
	}
	return reachesEndpointMain(ip, matching, rules, active, bound)
}

// The supervisor probes after cleanup and before installing its new UID 0
// exception. Remove only the old session's exact rules from the snapshot.
// Without a successful bound probe we also need proof of the IPv6 barrier.
func reachesEndpointMain(ip netip.Addr, matching map[uint32]int, rules []tunObject, active *tunJournal, bound bool) bool {
	if active == nil || active.Attempt != len(active.Objects) {
		return false
	}
	owned := map[string]bool{}
	for _, o := range active.Objects {
		if len(o.Wire) < 12 {
			return false
		}
		if o.Kind != "rule" || o.Wire[0] != endpointFamily(ip) {
			continue
		}
		key, err := o.canonical()
		if err != nil || owned[key] {
			return false
		}
		owned[key] = true
	}
	if len(owned) == 0 {
		return false
	}
	if !bound {
		barrier, err := tunRule(unix.AF_INET6, linuxTUNRuleStart+1, 0, unix.FR_ACT_UNREACHABLE, active.Mark).canonical()
		if err != nil || !owned[barrier] {
			return false
		}
	}

	var first uint32
	found, main := false, false
	for _, r := range rules {
		a, err := tunAttrs(r.Wire)
		if err != nil || r.Kind != "rule" {
			return false
		}
		match, valid := endpointDestination(ip, r.Wire, a)
		if !valid {
			return false
		}
		if raw, ok := a[unix.FRA_PRIORITY]; ok && len(raw) != 4 {
			return false
		}
		priority := tunValue(a, unix.FRA_PRIORITY)
		reserved := priority >= linuxTUNRuleStart && priority <= linuxTUNRuleEnd
		if reserved {
			key, err := r.canonical()
			if err != nil {
				return false
			}
			if owned[key] {
				delete(owned, key)
				continue
			}
			if !bound || r.marked(active.Mark) {
				return false
			}
		}
		uid := a[unix.FRA_UID_RANGE]
		if tunEndian.Uint32(r.Wire[8:12]) == 0 && (!match || len(uid) == 8 && tunEndian.Uint32(uid[:4]) != 0) {
			continue // A non-inverted selector for another destination or UID.
		}
		table := endpointTable(r.Wire, a)
		lookup := r.Wire[7] == unix.FR_ACT_TO_TBL && table != unix.RT_TABLE_UNSPEC && a[unix.FRA_L3MDEV] == nil
		prefix, present := matching[table]
		if lookup && !present {
			continue // Includes the usual local lookup and unrelated empty tables.
		}
		if reserved {
			return false // A foreign effective rule remains. F2 also checks empty reservations at startup.
		}
		physical := table == unix.RT_TABLE_MAIN || bound && ip.IsLoopback() && table == unix.RT_TABLE_LOCAL
		if raw, ok := a[unix.FRA_SUPPRESS_PREFIXLEN]; ok && lookup && physical {
			if len(raw) != 4 {
				return false
			}
			n := tunEndian.Uint32(raw)
			if n != ^uint32(0) && n >= uint32(prefix) {
				continue // A suppressed result falls through even behind the IPv6 barrier.
			}
		}
		permit := lookup && physical && endpointLookup(r.Wire, a)
		if bound && lookup && !permit && (priority < linuxTUNRuleStart || table == unix.RT_TABLE_MAIN) {
			// Earlier lookups already ran. A conditional main lookup can
			// still fall through to the ordinary one.
			continue
		}
		if found && priority >= first {
			if priority == first {
				main = false
			}
			continue
		}
		first, found = priority, true
		main = permit && (bound || priority > linuxTUNRuleEnd)
	}
	return main && len(owned) == 0
}

// Destination and prefix suppression are checked by the caller. The daemon and the
// replacement supervisor both perform their bound probe as UID 0.
func endpointLookup(wire []byte, attrs map[uint16][]byte) bool {
	if wire[2] != 0 || wire[3] != 0 || tunEndian.Uint32(wire[8:12]) != 0 {
		return false
	}
	for key, value := range attrs {
		switch key {
		case unix.FRA_TABLE, unix.FRA_PRIORITY, unix.FRA_PAD, unix.FRA_DST, unix.FRA_SUPPRESS_PREFIXLEN:
		case unix.FRA_UID_RANGE:
			if len(value) != 8 || tunEndian.Uint32(value[:4]) != 0 {
				return false
			}
		case unix.FRA_PROTOCOL:
			if len(value) != 1 {
				return false
			}
		case unix.FRA_SUPPRESS_IFGROUP:
			if tunValue(attrs, key) != ^uint32(0) {
				return false
			}
		default:
			return false
		}
	}
	return true
}

// RTA_TABLE and FRA_TABLE share an ID and override the one-byte header.
func endpointTable(wire []byte, attrs map[uint16][]byte) uint32 {
	if _, ok := attrs[unix.RTA_TABLE]; ok {
		return tunValue(attrs, unix.RTA_TABLE)
	}
	return uint32(wire[4])
}

func simpleEndpointRoute(wire []byte, attrs map[uint16][]byte, index int, sources map[netip.Addr]bool) bool {
	if wire[7] != unix.RTN_UNICAST || tunValue(attrs, unix.RTA_OIF) != uint32(index) ||
		tunEndian.Uint32(wire[8:12])&(unix.RTNH_F_DEAD|unix.RTNH_F_LINKDOWN|unix.RTM_F_CLONED) != 0 {
		return false
	}
	for key, value := range attrs {
		switch key {
		case unix.RTA_PREFSRC:
			source, ok := netip.AddrFromSlice(value)
			if !ok || endpointFamily(source) != wire[0] || sources != nil && !sources[source] {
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
