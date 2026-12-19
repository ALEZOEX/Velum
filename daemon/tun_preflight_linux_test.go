//go:build linux

package main

import (
	"velum/daemon/profile"

	"errors"
	"net"
	"net/netip"
	"os"
	"path/filepath"
	"reflect"
	"strings"
	"testing"

	"github.com/sagernet/netlink"
	"golang.org/x/sys/unix"
)

type memoryTUNResources struct {
	links  []netlink.Link
	rules  map[int][]netlink.Rule
	routes map[int][]netlink.Route
	addrs  map[int][]netlink.Addr
	fail   string
	calls  []string
	t      *testing.T
}

func (m *memoryTUNResources) LinkList() ([]netlink.Link, error) {
	m.calls = append(m.calls, "links")
	return m.links, m.failure("links")
}
func (m *memoryTUNResources) AddrList(link netlink.Link, family int) ([]netlink.Addr, error) {
	if link != nil {
		m.t.Fatal("must check addresses on all links")
	}
	key := familyName(family) + " addresses"
	m.calls = append(m.calls, key)
	return m.addrs[family], m.failure(key)
}
func (m *memoryTUNResources) RuleList(family int) ([]netlink.Rule, error) {
	key := familyName(family) + " rules"
	m.calls = append(m.calls, key)
	return m.rules[family], m.failure(key)
}
func (m *memoryTUNResources) RouteListFiltered(family int, filter *netlink.Route, mask uint64) ([]netlink.Route, error) {
	if filter == nil || filter.Table != unix.RT_TABLE_UNSPEC || mask != netlink.RT_FILTER_TABLE {
		m.t.Fatal("must dump all routing tables, not only main")
	}
	key := familyName(family) + " routes"
	m.calls = append(m.calls, key)
	return m.routes[family], m.failure(key)
}
func (m *memoryTUNResources) failure(key string) error {
	if m.fail == key {
		return errors.New("simulated netlink failure")
	}
	return nil
}
func familyName(family int) string {
	if family == netlink.FAMILY_V4 {
		return "IPv4"
	}
	return "IPv6"
}
func tunTestConfig(t *testing.T, ipv6 bool) map[string]any {
	t.Helper()
	cfg, err := profile.BuildConfigForOS(map[string]any{"type": "socks", "tag": "proxy", "server": "192.0.2.1", "server_port": 1080}, true, "", ConnectionSettings{IPv6: &ipv6}, "linux")
	if err != nil {
		t.Fatal(err)
	}
	return cfg
}
func ipNet(value string) *net.IPNet {
	_, prefix, err := net.ParseCIDR(value)
	if err != nil {
		panic(err)
	}
	return prefix
}

func TestTUNPreflightFreeResources(t *testing.T) {
	for _, ipv6 := range []bool{false, true} {
		t.Run(map[bool]string{false: "IPv4_only", true: "dual_stack"}[ipv6], func(t *testing.T) {
			m := &memoryTUNResources{t: t, rules: map[int][]netlink.Rule{
				netlink.FAMILY_V4: {{Priority: 9000, Table: 2022}, {Priority: 5270, Table: 52}, {Priority: 32766, Table: 254}},
				netlink.FAMILY_V6: {{Priority: 9000, Table: 2022}},
			}, routes: map[int][]netlink.Route{netlink.FAMILY_V4: {{Table: 2022, Dst: ipNet("0.0.0.0/1")}}}}
			if err := checkLinuxTUNResources(tunTestConfig(t, ipv6), m); err != nil {
				t.Fatal(err)
			}
			want := []string{"links", "IPv4 rules", "IPv4 routes", "IPv4 addresses", "IPv6 rules", "IPv6 routes", "IPv6 addresses"}
			if !reflect.DeepEqual(m.calls, want) {
				t.Fatalf("incomplete checks: %v", m.calls)
			}
		})
	}
}

func TestMainIPv6TransportWhileApplicationIPv6IsBlocked(t *testing.T) {
	const index = 7
	ip := netip.MustParseAddr("fd00:18::2")
	source := netlink.Addr{LinkIndex: index, IPNet: ipNet("fd00:18::1/128")}
	route := func(subnet string, metric uint32, kind byte) tunObject {
		r := tunRoute(netip.MustParsePrefix(subnet), index, metric)
		r.Wire[7] = kind
		return tunSetAttr(r, unix.RTA_TABLE, tunU32(unix.RT_TABLE_MAIN))
	}
	base := route("::/0", 10, unix.RTN_UNICAST)
	local := route("fd00:18::/64", 256, unix.RTN_UNICAST)
	deny := route("fd00:18::2/128", 500, unix.RTN_PROHIBIT)
	foreign := tunSetAttr(local, unix.RTA_TABLE, tunU32(12023))
	barrier := tunRule(unix.AF_INET6, linuxTUNRuleStart+1, 0, unix.FR_ACT_UNREACHABLE, 123456)
	active := &tunJournal{Mark: 123456, Objects: []tunObject{barrier}, Attempt: 1}
	empty := tunRule(unix.AF_INET6, 9000, 2022, unix.FR_ACT_TO_TBL, 1234)
	// The kernel's default IPv6 lookup has no selectors or Velum marker.
	header := make([]byte, 12)
	header[0], header[4], header[7] = unix.AF_INET6, unix.RT_TABLE_MAIN, unix.FR_ACT_TO_TBL
	main := tunSetAttr(tunObject{"rule", header}, unix.FRA_PRIORITY, tunU32(32766))
	main = tunSetAttr(main, unix.FRA_PROTOCOL, []byte{unix.RTPROT_KERNEL})
	if hasMainIPv6Transport(ip, index, []netlink.Addr{source}, []tunObject{base}, []tunObject{empty, main}, active) {
		t.Fatal("an unexplained IPv6 denial cannot be attributed to Velum")
	}
	for _, tc := range []struct {
		name   string
		routes []tunObject
		want   bool
	}{
		{"default", []tunObject{base}, true},
		{"connected", []tunObject{base, local}, true},
		{"unreferenced table only", []tunObject{foreign}, false},
		{"unreferenced table beside main", []tunObject{foreign, local}, true},
		{"nonmatching", []tunObject{route("fd00:19::/64", 1, unix.RTN_UNICAST)}, false},
		{"prohibit ahead of default", []tunObject{deny, base, local}, false},
		{"same routes in reverse order", []tunObject{local, base, deny}, false},
		{"unreachable", []tunObject{base, route("fd00:18::/64", 100, unix.RTN_UNREACHABLE)}, false},
		{"blackhole", []tunObject{base, route("fd00:18::/64", 100, unix.RTN_BLACKHOLE)}, false},
		{"throw", []tunObject{base, route("fd00:18::/64", 100, unix.RTN_THROW)}, false},
		{"more specific allowed", []tunObject{route("::/0", 1, unix.RTN_UNREACHABLE), local}, true},
		{"preferred denial", []tunObject{local, route("fd00:18::/64", 1, unix.RTN_UNREACHABLE)}, false},
		{"lower priority denial", []tunObject{route("fd00:18::/64", 900, unix.RTN_UNREACHABLE), local}, true},
		{"tie", []tunObject{local, route("fd00:18::/64", 256, unix.RTN_UNREACHABLE)}, false},
		{"unknown output", []tunObject{tunSetAttr(local, unix.RTA_OIF, tunU32(0))}, false},
		{"wrong output", []tunObject{base, tunSetAttr(local, unix.RTA_OIF, tunU32(index+1))}, false},
		{"multipath", []tunObject{tunSetAttr(local, unix.RTA_MULTIPATH, tunU32(1))}, false},
		{"unknown nexthop", []tunObject{tunSetAttr(local, 30, tunU32(1))}, false},
		{"source-specific", []tunObject{tunSetAttr(local, unix.RTA_SRC, ip.AsSlice())}, false},
		{"unassigned preferred source", []tunObject{tunSetAttr(local, unix.RTA_PREFSRC, ip.AsSlice())}, false},
		{"assigned preferred source", []tunObject{tunSetAttr(local, unix.RTA_PREFSRC, source.IP)}, true},
		{"short metric", []tunObject{tunSetAttr(local, unix.RTA_PRIORITY, []byte{1})}, false},
		{"malformed route", []tunObject{local, {Kind: "route", Wire: []byte{unix.AF_INET6}}}, false},
	} {
		t.Run(tc.name, func(t *testing.T) {
			got := hasMainIPv6Transport(ip, index, []netlink.Addr{source}, tc.routes, []tunObject{empty, barrier, main}, active)
			if got != tc.want {
				t.Fatalf("main IPv6 path = %t, want %t", got, tc.want)
			}
		})
	}
	for _, addr := range []netlink.Addr{
		{}, {LinkIndex: index, IPNet: ipNet("fe80::1/128")}, {LinkIndex: index, IPNet: source.IPNet, Flags: unix.IFA_F_TENTATIVE},
	} {
		if hasMainIPv6Transport(ip, index, []netlink.Addr{addr}, []tunObject{base}, []tunObject{barrier, main}, active) {
			t.Fatal("accepted unusable source address")
		}
	}
	for _, policy := range []tunObject{
		tunRule(unix.AF_INET6, 9000, 12023, unix.FR_ACT_TO_TBL, 1234),
		tunRule(unix.AF_INET6, 9000, 0, unix.FR_ACT_UNREACHABLE, 1234),
	} {
		if hasMainIPv6Transport(ip, index, []netlink.Addr{source}, []tunObject{foreign, base}, []tunObject{policy, barrier, main}, active) {
			t.Fatal("ignored a conflicting policy ahead of Velum")
		}
	}
	// After the old rules disappear, the supervisor probes before the new
	// endpoint exception exists. The remaining RPDB must still reach main.
	block := func(priority int) tunObject {
		return tunRule(unix.AF_INET6, priority, 0, unix.FR_ACT_UNREACHABLE, 789012)
	}
	suppressed := tunSetAttr(tunSetAttr(main, unix.FRA_PRIORITY, tunU32(29999)), unix.FRA_SUPPRESS_PREFIXLEN, tunU32(0))
	for _, tc := range []struct {
		name  string
		rules []tunObject
		want  bool
	}{
		{"missing main", []tunObject{barrier, empty}, false},
		{"only conditional main", []tunObject{barrier, tunSetAttr(main, unix.FRA_IIFNAME, []byte("lo\x00"))}, false},
		{"suppressed main", []tunObject{barrier, tunSetAttr(main, unix.FRA_SUPPRESS_PREFIXLEN, tunU32(0))}, false},
		{"suppressed default then main", []tunObject{barrier, suppressed, main}, true},
		{"suppressed default then denial", []tunObject{barrier, suppressed, block(30000), main}, false},
		{"denial behind barrier", []tunObject{barrier, block(30000), main}, false},
		{"denial behind barrier reversed", []tunObject{main, block(30000), barrier}, false},
		{"foreign rule at transport priority", []tunObject{block(linuxTUNRuleStart), barrier, main}, false},
		{"duplicate barrier", []tunObject{barrier, block(linuxTUNRuleStart + 1), main}, false},
		{"foreign policy at main priority", []tunObject{barrier, main, block(32766)}, false},
		{"conditional barrier", []tunObject{tunSetAttr(barrier, unix.FRA_UID_RANGE, make([]byte, 8)), main}, false},
		{"other populated table", []tunObject{barrier, tunSetAttr(empty, unix.FRA_TABLE, tunU32(12023)), main}, false},
		{"empty table after barrier", []tunObject{barrier, tunSetAttr(empty, unix.FRA_PRIORITY, tunU32(30000)), main}, true},
		{"denial after main", []tunObject{barrier, main, block(40000)}, true},
	} {
		t.Run(tc.name, func(t *testing.T) {
			got := hasMainIPv6Transport(ip, index, []netlink.Addr{source}, []tunObject{base, foreign}, tc.rules, active)
			if got != tc.want {
				t.Fatalf("main IPv6 policy = %t, want %t", got, tc.want)
			}
		})
	}
	transport := tunEndpointTransportRules(netip.MustParseAddr("fd00:18::3"), active.Mark)
	active.Objects = append(active.Objects, transport...)
	active.Attempt = len(active.Objects)
	dump := []tunObject{empty, transport[0], transport[1], barrier, main}
	if !reachesEndpointMain(ip, map[uint32]int{unix.RT_TABLE_MAIN: 0}, dump, active, false) {
		t.Fatal("the current transport's own exception will disappear with it")
	}
	for _, tc := range []struct {
		name  string
		rules []tunObject
		plan  *tunJournal
	}{
		{"missing journal", dump, nil},
		{"incomplete journal", dump, &tunJournal{Mark: active.Mark, Objects: active.Objects, Attempt: 1}},
		{"missing old exception", []tunObject{transport[0], barrier, main}, active},
		{"duplicate old exception", append(dump, transport[0]), active},
		{"same mark different selector", []tunObject{tunSetAttr(transport[0], unix.FRA_IIFNAME, []byte("lo\x00")), transport[1], barrier, main}, active},
	} {
		t.Run(tc.name, func(t *testing.T) {
			if reachesEndpointMain(ip, map[uint32]int{unix.RT_TABLE_MAIN: 0}, tc.rules, tc.plan, false) {
				t.Fatal("accepted unconfirmed ownership")
			}
		})
	}
}

func TestBoundEndpointPolicyAfterTUNRemoval(t *testing.T) {
	for _, host := range []string{"198.18.0.2", "fd00:18::2"} {
		ip := netip.MustParseAddr(host)
		family := byte(unix.AF_INET)
		if ip.Is6() {
			family = unix.AF_INET6
		}
		route := tunRoute(netip.PrefixFrom(ip, ip.BitLen()), 7, 100)
		physical := tunSetAttr(route, unix.RTA_TABLE, tunU32(unix.RT_TABLE_MAIN))
		other := tunSetAttr(route, unix.RTA_TABLE, tunU32(12023))
		lookup := func(priority uint32) tunObject {
			header := make([]byte, 12)
			header[0], header[4], header[7] = family, unix.RT_TABLE_MAIN, unix.FR_ACT_TO_TBL
			return tunSetAttr(tunObject{"rule", header}, unix.FRA_PRIORITY, tunU32(priority))
		}
		to := func(rule tunObject, dst netip.Addr) tunObject {
			return tunPrefix(rule, netip.PrefixFrom(dst, dst.BitLen()), false)
		}
		main := lookup(32766)
		deny := to(tunRule(int(family), 30000, 0, unix.FR_ACT_UNREACHABLE, 17), ip)
		permit := to(lookup(29999), ip)
		nonroot := append(tunU32(1000), tunU32(1000)...)
		owned := tunEndpointTransportRules(ip, 123456)
		active := &tunJournal{Mark: 123456, Objects: owned, Attempt: len(owned)}
		for _, tc := range []struct {
			name  string
			rules []tunObject
			want  bool
		}{
			{"ordinary main", []tunObject{main}, true},
			{"no main", nil, false},
			{"hidden denial", []tunObject{deny, main}, false},
			{"hidden denial reversed", []tunObject{main, deny}, false},
			{"foreign denial at transport priority", []tunObject{tunSetAttr(deny, unix.FRA_PRIORITY, tunU32(linuxTUNRuleStart)), main}, false},
			{"duplicate transport rule", []tunObject{owned[0], main}, false},
			{"foreign empty table still checked by F2", []tunObject{tunSetAttr(lookup(linuxTUNRuleStart), unix.FRA_TABLE, tunU32(12024)), main}, true},
			{"matching destination", []tunObject{deny, main, permit}, true},
			{"matching early destination", []tunObject{to(lookup(9000), ip), deny, main}, true},
			{"unrelated destination", []tunObject{to(lookup(29999), ip.Next()), deny, main}, false},
			{"unrelated denial", []tunObject{to(tunRule(int(family), 30000, 0, unix.FR_ACT_PROHIBIT, 18), ip.Next()), main}, true},
			{"matching root", []tunObject{tunSetAttr(permit, unix.FRA_UID_RANGE, make([]byte, 8)), deny, main}, true},
			{"unrelated UID", []tunObject{tunSetAttr(permit, unix.FRA_UID_RANGE, nonroot), deny, main}, false},
			{"unrelated UID denial", []tunObject{tunSetAttr(deny, unix.FRA_UID_RANGE, nonroot), main}, true},
			{"inverted permit", []tunObject{tunInvert(to(lookup(29999), ip)), deny, main}, false},
			{"tied permit", []tunObject{to(lookup(30000), ip), deny, main}, false},
			{"tied permit reversed", []tunObject{deny, to(lookup(30000), ip), main}, false},
			{"early populated table", []tunObject{tunSetAttr(lookup(9000), unix.FRA_TABLE, tunU32(12023)), main}, true},
			{"late populated table", []tunObject{tunSetAttr(lookup(30000), unix.FRA_TABLE, tunU32(12023)), main}, false},
			{"late empty table", []tunObject{tunSetAttr(lookup(30000), unix.FRA_TABLE, tunU32(12024)), main}, true},
			{"suppressed lookup then main", []tunObject{tunSetAttr(lookup(30000), unix.FRA_SUPPRESS_PREFIXLEN, tunU32(0)), main}, true},
			{"specific route despite suppressed default", []tunObject{tunSetAttr(permit, unix.FRA_SUPPRESS_PREFIXLEN, tunU32(0)), deny, main}, true},
			{"specific route itself suppressed", []tunObject{tunSetAttr(permit, unix.FRA_SUPPRESS_PREFIXLEN, tunU32(uint32(ip.BitLen()))), deny, main}, false},
			{"malformed destination", []tunObject{tunSetAttr(permit, unix.FRA_DST, []byte{1}), main}, false},
		} {
			t.Run(host+"/"+tc.name, func(t *testing.T) {
				rules := append(owned[:len(owned):len(owned)], tc.rules...)
				if got := endpointPolicy(ip, 7, nil, []tunObject{physical, other, route}, rules, active); got != tc.want {
					t.Fatalf("bound policy after TUN removal = %t, want %t", got, tc.want)
				}
			})
		}
		// NetworkManager-style suppression can keep connected routes in
		// main while sending default traffic to a later policy table.
		suppress := tunSetAttr(lookup(29999), unix.FRA_SUPPRESS_PREFIXLEN, tunU32(0))
		rules := []tunObject{owned[0], owned[1], suppress, deny, main}
		subnet := 24
		if ip.Is6() {
			subnet = 64
		}
		connected := tunSetAttr(tunRoute(netip.PrefixFrom(ip, subnet).Masked(), 7, 100), unix.RTA_TABLE, tunU32(unix.RT_TABLE_MAIN))
		gateway := tunSetAttr(tunRoute(netip.PrefixFrom(ip, 0).Masked(), 7, 100), unix.RTA_TABLE, tunU32(unix.RT_TABLE_MAIN))
		for _, tc := range []struct {
			name   string
			routes []tunObject
			want   bool
		}{
			{"connected", []tunObject{gateway, connected}, true},
			{"connected without default", []tunObject{connected}, true},
			{"only suppressed default", []tunObject{gateway}, false},
			{"no family routes", nil, false},
			{"ambiguous route", []tunObject{connected, connected}, false},
			{"other uplink", []tunObject{tunSetAttr(connected, unix.RTA_OIF, tunU32(8))}, false},
			{"source-specific route", []tunObject{tunSetAttr(connected, unix.RTA_SRC, ip.AsSlice())}, false},
		} {
			t.Run(host+"/suppress/"+tc.name, func(t *testing.T) {
				if got := endpointPolicy(ip, 7, nil, tc.routes, rules, active); got != tc.want {
					t.Fatalf("main suppress_prefixlength 0 = %t, want %t", got, tc.want)
				}
			})
		}
	}
}

func TestTUNPreflightRejectsEveryCleanupPriority(t *testing.T) {
	for _, family := range []int{netlink.FAMILY_V4, netlink.FAMILY_V6} {
		for priority := linuxTUNRuleStart; priority <= linuxTUNRuleEnd; priority++ {
			m := &memoryTUNResources{t: t, rules: map[int][]netlink.Rule{family: {{Priority: priority, Table: 999}}}}
			before := append([]netlink.Rule(nil), m.rules[family]...)
			err := checkLinuxTUNResources(tunTestConfig(t, false), m)
			if err == nil || !strings.Contains(err.Error(), familyName(family)+" policy rule") {
				t.Fatalf("priority %d: %v", priority, err)
			}
			if !reflect.DeepEqual(m.rules[family], before) {
				t.Fatal("foreign rules changed")
			}
		}
	}
}

func TestTUNPreflightRejectsReferencedOrOccupiedResources(t *testing.T) {
	for _, family := range []int{netlink.FAMILY_V4, netlink.FAMILY_V6} {
		for _, tc := range []struct {
			name    string
			rules   []netlink.Rule
			routes  []netlink.Route
			addrs   []netlink.Addr
			message string
		}{
			{"table_reference", []netlink.Rule{{Priority: 123, Table: linuxTUNTable}}, nil, nil, "ссылается на таблицу"},
			{"goto", []netlink.Rule{{Priority: 123, Goto: linuxTUNRuleEnd}}, nil, nil, "goto"},
			{"input_link", []netlink.Rule{{Priority: 123, IifName: "velum0"}}, nil, nil, "ссылается на velum0"},
			{"output_link", []netlink.Rule{{Priority: 123, OifName: "velum0"}}, nil, nil, "ссылается на velum0"},
			{"occupied_table", nil, []netlink.Route{{Table: linuxTUNTable}}, nil, "содержит маршрут"},
			{"connected_subnet", nil, []netlink.Route{{Table: 254, Scope: netlink.SCOPE_LINK, Dst: ipNet(map[int]string{netlink.FAMILY_V4: "172.28.0.0/16", netlink.FAMILY_V6: "fdfe:7665:6c75::/64"}[family])}}, nil, "пересекаются"},
			{"interface_address", nil, nil, []netlink.Addr{{IPNet: ipNet(map[int]string{netlink.FAMILY_V4: "172.28.0.2/32", netlink.FAMILY_V6: "fdfe:7665:6c75::2/128"}[family])}}, "пересекаются"},
		} {
			t.Run(familyName(family)+"/"+tc.name, func(t *testing.T) {
				m := &memoryTUNResources{t: t, rules: map[int][]netlink.Rule{family: tc.rules}, routes: map[int][]netlink.Route{family: tc.routes}, addrs: map[int][]netlink.Addr{family: tc.addrs}}
				err := checkLinuxTUNResources(tunTestConfig(t, true), m)
				if err == nil || !strings.Contains(err.Error(), tc.message) {
					t.Fatalf("unexpected error: %v", err)
				}
			})
		}
	}
	m := &memoryTUNResources{t: t, links: []netlink.Link{&netlink.Dummy{LinkAttrs: netlink.LinkAttrs{Name: "velum0"}}}}
	if err := checkLinuxTUNResources(tunTestConfig(t, true), m); err == nil || !strings.Contains(err.Error(), "интерфейс velum0 уже существует") {
		t.Fatalf("unexpected error: %v", err)
	}
}

func TestTUNPreflightFailsClosedOnInspectionError(t *testing.T) {
	for _, key := range []string{"links", "IPv4 rules", "IPv4 routes", "IPv4 addresses", "IPv6 rules", "IPv6 routes", "IPv6 addresses"} {
		t.Run(key, func(t *testing.T) {
			m := &memoryTUNResources{t: t, fail: key}
			err := checkLinuxTUNResources(tunTestConfig(t, true), m)
			if err == nil || !strings.Contains(err.Error(), "simulated netlink failure") {
				t.Fatalf("inspection failure was ignored: %v", err)
			}
		})
	}
}

func TestTUNPreflightRejectsUnsupportedConfig(t *testing.T) {
	for _, key := range []string{"auto_redirect", "route_address", "route_address_set", "route_exclude_address_set", "strict_route", "file_descriptor", "iproute2_table_index", "iproute2_rule_index", "interface_name", "auto_route", "include_uid", "address"} {
		t.Run(key, func(t *testing.T) {
			cfg := tunTestConfig(t, true)
			cfg["inbounds"].([]any)[1].(map[string]any)[key] = "unexpected"
			m := &memoryTUNResources{t: t}
			if err := checkLinuxTUNResources(cfg, m); err == nil {
				t.Fatal("unchecked configuration accepted")
			}
			if len(m.calls) != 0 {
				t.Fatal("invalid config was inspected")
			}
		})
	}
}

// A fake core accepts check but makes run observable without touching any OS
// network resources. The same boundary guards normal and companion TUN starts.
func TestTUNConflictPreventsChildStart(t *testing.T) {
	dir := t.TempDir()
	core := filepath.Join(dir, "core")
	marker := filepath.Join(dir, "ran")
	if err := os.WriteFile(core, []byte("#!/bin/sh\nif [ \"$1\" = check ]; then exit 0; fi\ntouch \""+marker+"\"\nexit 1\n"), 0700); err != nil {
		t.Fatal(err)
	}
	for _, late := range []bool{false, true} {
		calls := 0
		s := &service{core: core, dir: dir, tun: true, state: "disconnected", tunPreflight: func(cfg map[string]any) error {
			calls++
			if late && calls == 1 {
				return nil
			}
			return errors.New("TUN не запущен: occupied IPv6 priority")
		}}
		err := s.connectRequest(ConnectRequest{URI: validVLESS, Settings: ConnectionSettings{Mode: "tun"}})
		if err == nil || !strings.Contains(err.Error(), "occupied IPv6") {
			t.Fatalf("conflict lost: %v", err)
		}
		s.stop()
		s.stop()
		if _, err = os.Stat(marker); !errors.Is(err, os.ErrNotExist) {
			t.Fatal("core run was invoked despite conflict")
		}
		if s.cmd != nil {
			t.Fatal("core process exists after rejected start")
		}
	}
}

func TestTUNRetryDoesNotAssumeStaleRulesAreOwned(t *testing.T) {
	m := &memoryTUNResources{t: t, rules: map[int][]netlink.Rule{netlink.FAMILY_V6: {{Priority: linuxTUNRuleStart, Table: linuxTUNTable}}}}
	cfg := tunTestConfig(t, true)
	for range 3 {
		if err := checkLinuxTUNResources(cfg, m); err == nil {
			t.Fatal("restart must not adopt or delete stale-looking rules")
		}
	}
	if len(m.rules[netlink.FAMILY_V6]) != 1 {
		t.Fatal("stale rules removed")
	}
}
