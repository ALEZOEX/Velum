package profile_test

import (
	"reflect"
	"slices"
	"testing"

	"velum/daemon/profile"
)

func TestExactDomainUsesSameOrderForDNSAndTraffic(t *testing.T) {
	for _, platform := range []string{"android", "windows", "linux"} {
		t.Run(platform, func(t *testing.T) {
			settings := profile.ConnectionSettings{RouteMode: "rules", Rules: []profile.RouteRule{
				{Type: "domainExact", Value: "Login.EXAMPLE.org", Action: "block"},
				{Type: "domainExact", Value: "cdn.example.org", Action: "direct"},
				{Type: "domain", Value: "example.org", Action: "proxy"},
			}}
			cfg, err := profile.BuildConfigForOS(map[string]any{"tag": "proxy"}, true, "", settings, platform)
			if err != nil {
				t.Fatal(err)
			}
			check := func(section string, offset int, dest string, direct string, remote string) {
				t.Helper()
				got := cfg[section].(map[string]any)["rules"].([]any)[offset:]
				want := []any{
					map[string]any{"domain": []string{"login.example.org"}, "action": "reject"},
					map[string]any{"domain": []string{"cdn.example.org"}, "action": "route", dest: direct},
					map[string]any{"domain_suffix": []string{"example.org"}, "action": "route", dest: remote},
				}
				if !reflect.DeepEqual(got, want) {
					t.Errorf("%s: got %#v, want %#v", section, got, want)
				}
			}
			check("route", 2, "outbound", "direct", "proxy")
			check("dns", 0, "server", "direct-dns", "remote")
		})
	}
}

func TestBadExactDomainDoesNotCompile(t *testing.T) {
	for _, name := range []string{"", ".example.org", "*.example.org", "example.org.", "10.0.0.1", "full:example.org", "a..b", "a.b/"} {
		t.Run(name, func(t *testing.T) {
			settings := profile.ConnectionSettings{RouteMode: "rules", Rules: []profile.RouteRule{{Type: "domainExact", Value: name, Action: "direct"}}}
			if _, err := profile.BuildConfigWithOutbound(map[string]any{"tag": "proxy"}, false, "", settings); err == nil {
				t.Errorf("invalid exact domain accepted: %q", name)
			}
		})
	}
}

func TestDestinationRules(t *testing.T) {
	settings := profile.ConnectionSettings{RouteMode: "rules", Rules: []profile.RouteRule{
		{Type: "ip", Action: "direct", Value: "192.0.2.7"},
		{Type: "ip", Action: "proxy", Value: "2001:DB8::7"},
		{Type: "ip", Action: "block", Value: "::ffff:192.0.2.8"},
		{Type: "port", Action: "block", Value: "443"},
		{Type: "port", Action: "direct", Value: "1000-1100"},
		{Type: "port", Action: "proxy", Value: "1-65535"},
		{Type: "protocol", Action: "proxy", Value: "TCP"},
		{Type: "protocol", Action: "direct", Value: "udp"},
		{Type: "process", Action: "proxy", Value: "EpicGamesLauncher.exe"},
		{Type: "process", Action: "block", Value: "/opt/Launcher"},
	}}
	want := []any{
		map[string]any{"action": "sniff"},
		map[string]any{"action": "hijack-dns", "protocol": "dns"},
		map[string]any{"action": "route", "outbound": "direct", "ip_cidr": []string{"192.0.2.7/32"}},
		map[string]any{"action": "route", "outbound": "proxy", "ip_cidr": []string{"2001:db8::7/128"}},
		map[string]any{"action": "reject", "ip_cidr": []string{"192.0.2.8/32"}},
		map[string]any{"action": "reject", "port": []uint16{443}},
		map[string]any{"action": "route", "outbound": "direct", "port_range": []string{"1000:1100"}},
		map[string]any{"action": "route", "outbound": "proxy", "port_range": []string{"1:65535"}},
		map[string]any{"action": "route", "outbound": "proxy", "network": "tcp"},
		map[string]any{"action": "route", "outbound": "direct", "network": "udp"},
		map[string]any{"action": "route", "outbound": "proxy", "process_name": []string{"EpicGamesLauncher.exe"}},
		map[string]any{"action": "reject", "process_path": []string{"/opt/Launcher"}},
	}
	guardIndex := len(want)
	for _, k := range []string{"http", "tls", "quic", "bittorrent", "stun"} {
		settings.Rules = append(settings.Rules, profile.RouteRule{Type: "protocol", Action: "block", Value: k})
		want = append(want, map[string]any{"action": "reject", "protocol": k})
	}
	for _, platform := range []string{"linux", "windows", "android"} {
		t.Run(platform, func(t *testing.T) {
			input := settings
			expected := slices.Clone(want)
			if platform == "windows" {
				input.Rules = slices.Clone(settings.Rules)
				input.Rules[9].Value = "Launcher.exe"
				expected[guardIndex-1] = map[string]any{"action": "reject", "process_name": []string{"Launcher.exe"}}
			}
			cfg, err := profile.BuildConfigForOS(map[string]any{"tag": "proxy"}, true, "", input, platform)
			if err != nil {
				t.Fatal(err)
			}
			if platform == "linux" || platform == "windows" {
				expected = slices.Insert(expected, guardIndex, any(unknownProcessOn(platform)))
			}
			if got := cfg["route"].(map[string]any)["rules"]; !reflect.DeepEqual(got, expected) {
				t.Fatalf("route precedence or selectors changed: %#v", got)
			}
			dns := cfg["dns"].(map[string]any)
			if dns["final"] != "remote" || len(dns["rules"].([]any)) != 0 {
				t.Fatalf("non-domain rules affected DNS: %v", dns)
			}
		})
	}
}

func TestRejectInvalidDestinationRules(t *testing.T) {
	for kind, values := range map[string][]string{
		"ip":       {"1.2.3", "example.org", "192.0.2.1/32", "2001:db8::1/128", "[::1]", "fe80::1%lo", "192.0.2.7:80"},
		"port":     {"0", "65536", "-1", "+1", "1.5", "2-1", "1-", "0-3", "1-65536", "443:444", "1-2-3", "80,443", "80 - 90"},
		"protocol": {"dns", "DNS", "ip", "https", "tcp,udp", "unknown"},
	} {
		for _, value := range values {
			t.Run(kind+"/"+value, func(t *testing.T) {
				settings := profile.ConnectionSettings{RouteMode: "rules", Rules: []profile.RouteRule{{Type: kind, Value: value, Action: "direct"}}}
				if _, err := profile.BuildConfigWithOutbound(map[string]any{"tag": "proxy"}, true, "", settings); err == nil {
					t.Fatalf("invalid %s accepted: %q", kind, value)
				}
			})
		}
	}
}
