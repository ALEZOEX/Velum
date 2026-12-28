package profile_test

import (
	"reflect"
	"testing"

	"velum/daemon/profile"
)

func TestRejectNumericDomainSuffix(t *testing.T) {
	// A sniffed HTTP Host can be an IP. The suffix "2.1" would also
	// send unrelated hosts such as 192.0.2.1 to a direct outbound.
	for _, value := range []string{"2.1", " .2.1 ", "192.0.2.1"} {
		settings := profile.ConnectionSettings{RouteMode: "rules", Rules: []profile.RouteRule{
			{Type: "domain", Action: "direct", Value: value},
		}}
		out := map[string]any{"tag": "proxy"}
		if _, err := profile.BuildConfigWithOutbound(out, true, "", settings); err == nil {
			t.Errorf("accepted numeric domain %q for routing and DNS", value)
		}
		cfg, err := profile.BuildConfigWithOutbound(out, true, "", profile.ConnectionSettings{})
		if err != nil {
			t.Fatal(err)
		}
		if err := profile.ApplyExclusions(cfg, []string{value}); err == nil {
			t.Errorf("accepted numeric direct exclusion %q", value)
		}
	}
}

func TestDirectExclusionsFollowTrafficRulesWithoutChangingDNSOrTUN(t *testing.T) {
	settings := profile.ConnectionSettings{RouteMode: "rules", Rules: []profile.RouteRule{
		{Type: "domainExact", Value: "2.1.example.org", Action: "proxy"},
		{Type: "process", Value: "Launcher", Action: "block"},
		{Type: "port", Value: "443", Action: "proxy"},
		{Type: "protocol", Value: "quic", Action: "block"},
		{Type: "domain", Value: "example.org", Action: "direct"},
	}}
	cfg, err := profile.BuildConfigForOS(map[string]any{"tag": "proxy"}, true, "", settings, "linux")
	if err != nil {
		t.Fatal(err)
	}
	if err := profile.ApplyExclusions(cfg, []string{"other.test", "192.0.2.1/32"}); err != nil {
		t.Fatal(err)
	}
	profile.ProtectMixedNames(cfg)
	wantRoute := []any{
		map[string]any{"action": "sniff"},
		map[string]any{"action": "hijack-dns", "protocol": "dns"},
		map[string]any{"action": "route", "domain": []string{"2.1.example.org"}, "outbound": "proxy"},
		map[string]any{"action": "reject", "process_name": []string{"Launcher"}},
		unknownTUNProcess(),
		map[string]any{"action": "route", "port": []uint16{443}, "outbound": "proxy"},
		map[string]any{"action": "reject", "protocol": "quic"},
		map[string]any{"action": "route", "domain_suffix": []string{"example.org"}, "outbound": "direct"},
		map[string]any{"action": "route", "domain_suffix": []string{"other.test"}, "outbound": "direct"},
		map[string]any{"action": "route", "ip_cidr": []string{"192.0.2.1/32"}, "outbound": "direct"},
	}
	if got := cfg["route"].(map[string]any)["rules"]; !reflect.DeepEqual(got, wantRoute) {
		t.Errorf("traffic rules: %#v", got)
	}
	wantDNS := []any{
		map[string]any{"action": "route", "domain": []string{"2.1.example.org"}, "server": "remote"},
		map[string]any{"action": "route", "domain_suffix": []string{"example.org"}, "server": "direct-dns"},
	}
	if got := cfg["dns"].(map[string]any)["rules"]; !reflect.DeepEqual(got, wantDNS) {
		t.Errorf("DNS rules: %#v", got)
	}
	tun := cfg["inbounds"].([]any)[1].(map[string]any)
	if tun["type"] != "tun" || tun["route_exclude_address"] != nil {
		t.Errorf("direct exclusions must stay inside TUN: %#v", tun)
	}
}

func TestDNSIPv6AuthorityBeforeApplyingRoutes(t *testing.T) {
	// In a URL, the final IPv6 component must not be interpreted as a
	// port on a different resolver. A bare address remains supported.
	for _, platform := range []string{"android", "linux", "windows"} {
		t.Run(platform, func(t *testing.T) {
			settings := profile.ConnectionSettings{RouteMode: "rules", Rules: []profile.RouteRule{
				{Type: "domainExact", Value: "login.example.org", Action: "block"},
				{Type: "domain", Value: "example.org", Action: "direct"},
			}}
			build := func(remote, direct string) (map[string]any, error) {
				settings.DNS, settings.DirectDNS = remote, direct
				return profile.BuildConfigForOS(map[string]any{"tag": "proxy"}, true, "", settings, platform)
			}
			const ambiguous = "udp://2001:db8::1:2"
			for _, pair := range [][2]string{{ambiguous, ""}, {"", ambiguous}} {
				if cfg, err := build(pair[0], pair[1]); err == nil || cfg != nil {
					t.Errorf("accepted ambiguous resolver %q: %#v", pair, cfg["dns"])
				}
			}
			cfg, err := build("2001:db8::1:2", "udp://[2001:db8::1]:2")
			if err != nil {
				t.Fatal(err)
			}
			servers := cfg["dns"].(map[string]any)["servers"].([]any)
			remote, direct := servers[0].(map[string]any), servers[1].(map[string]any)
			if remote["server"] != "2001:db8::1:2" || remote["server_port"] != 53 ||
				direct["server"] != "2001:db8::1" || direct["server_port"] != 2 {
				t.Fatalf("wrong resolver endpoints: %#v", servers)
			}
		})
	}
}
