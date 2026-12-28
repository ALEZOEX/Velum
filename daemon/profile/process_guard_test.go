package profile_test

import (
	"reflect"
	"regexp"
	"slices"
	"testing"

	"velum/daemon/profile"
)

func unknownTUNProcess(selectors ...any) map[string]any {
	return unknownProcessOn("linux", selectors...)
}

func unknownProcessOn(platform string, selectors ...any) map[string]any {
	pattern := ".+"
	if platform == "windows" {
		pattern = "^[^:]"
	}
	return map[string]any{
		"type": "logical", "mode": "and", "action": "reject",
		"rules": append([]any{
			map[string]any{"inbound": "tun"},
			map[string]any{"process_path_regex": []string{pattern}, "invert": true},
		}, selectors...),
	}
}

func TestUnknownProcessBeforeDirect(t *testing.T) {
	settings := profile.ConnectionSettings{RouteMode: "rules", Rules: []profile.RouteRule{
		{Type: "domain", Value: "early.test", Action: "direct"},
		{Type: "process", Value: "EpicGamesLauncher.exe", Action: "proxy"},
		{Type: "process", Value: "/opt/Other", Action: "direct"},
		{Type: "protocol", Value: "quic", Action: "proxy"},
		{Type: "port", Value: "8080", Action: "direct"},
	}}
	base := []any{
		map[string]any{"action": "sniff"},
		map[string]any{"action": "hijack-dns", "protocol": "dns"},
		map[string]any{"action": "route", "outbound": "direct", "domain_suffix": []string{"early.test"}},
		map[string]any{"action": "route", "outbound": "proxy", "process_name": []string{"EpicGamesLauncher.exe"}},
		map[string]any{"action": "route", "outbound": "direct", "process_path": []string{"/opt/Other"}},
		map[string]any{"action": "route", "outbound": "proxy", "protocol": "quic"},
		map[string]any{"action": "route", "outbound": "direct", "port": []uint16{8080}},
		map[string]any{"action": "route", "outbound": "direct", "domain_suffix": []string{"other.test"}},
		map[string]any{"action": "route", "outbound": "direct", "ip_cidr": []string{"192.0.2.0/24"}},
	}
	for _, tc := range []struct {
		platform string
		tun      bool
	}{
		{"linux", true}, {"linux", false}, {"windows", true}, {"windows", false}, {"android", true},
	} {
		want := slices.Clone(base)
		input := settings
		if tc.platform == "windows" {
			input.Rules = slices.Clone(settings.Rules)
			input.Rules[2].Value = "Other.exe"
			want[4] = map[string]any{"action": "route", "outbound": "direct", "process_name": []string{"Other.exe"}}
		}
		cfg, err := profile.BuildConfigForOS(map[string]any{"tag": "proxy"}, tc.tun, "", input, tc.platform)
		if err != nil {
			t.Fatal(err)
		}
		if err := profile.ApplyExclusions(cfg, []string{"other.test", "192.0.2.0/24"}); err != nil {
			t.Fatal(err)
		}
		if (tc.platform == "linux" || tc.platform == "windows") && tc.tun {
			want = slices.Insert(want, 8, any(unknownProcessOn(tc.platform, map[string]any{"ip_cidr": []string{"192.0.2.0/24"}})))
			want = slices.Insert(want, 7, any(unknownProcessOn(tc.platform, map[string]any{"domain_suffix": []string{"other.test"}})))
			want = slices.Insert(want, 6, any(unknownProcessOn(tc.platform, map[string]any{"port": []uint16{8080}})))
		}
		if got := cfg["route"].(map[string]any)["rules"]; !reflect.DeepEqual(got, want) {
			t.Errorf("%s tun=%t routes: %#v", tc.platform, tc.tun, got)
		}
		wantDNS := []any{map[string]any{"action": "route", "server": "direct-dns", "domain_suffix": []string{"early.test"}}}
		if got := cfg["dns"].(map[string]any)["rules"]; !reflect.DeepEqual(got, wantDNS) {
			t.Errorf("%s DNS: %#v", tc.platform, got)
		}
	}
}

func TestUnknownProcessOnlyGuardsUnsafeFallbacks(t *testing.T) {
	for _, action := range []string{"direct", "proxy", "block"} {
		settings := profile.ConnectionSettings{RouteMode: "rules", Rules: []profile.RouteRule{
			{Type: "process", Value: "/opt/Launcher", Action: action},
		}}
		cfg, err := profile.BuildConfigForOS(map[string]any{"tag": "proxy"}, true, "", settings, "linux")
		if err != nil {
			t.Fatal(err)
		}
		got := cfg["route"].(map[string]any)["rules"].([]any)[3:]
		if action == "block" {
			if !reflect.DeepEqual(got, []any{unknownTUNProcess()}) {
				t.Errorf("block bypass to final proxy: %#v", got)
			}
		} else if len(got) != 0 {
			t.Errorf("%s: unnecessary guard: %#v", action, got)
		}
		if err := profile.ApplyExclusions(cfg, []string{"office.test"}); err != nil {
			t.Fatal(err)
		}
		got = cfg["route"].(map[string]any)["rules"].([]any)[3:]
		var want []any
		switch action {
		case "block":
			want = append(want, unknownTUNProcess())
		case "proxy":
			want = append(want, unknownTUNProcess(map[string]any{"domain_suffix": []string{"office.test"}}))
		}
		want = append(want, map[string]any{"action": "route", "outbound": "direct", "domain_suffix": []string{"office.test"}})
		if !reflect.DeepEqual(got, want) {
			t.Errorf("%s after exclusions: %#v", action, got)
		}
	}
}

func TestMixedReplayExcludesTUNProcessGuard(t *testing.T) {
	settings := profile.ConnectionSettings{RouteMode: "rules", Rules: []profile.RouteRule{
		{Type: "ip", Value: "192.0.2.1", Action: "block"},
		{Type: "process", Value: "Launcher", Action: "proxy"},
		{Type: "domain", Value: "office.test", Action: "direct"},
	}}
	compile := func(tun bool) []any {
		t.Helper()
		cfg, err := profile.BuildConfigForOS(map[string]any{"tag": "proxy"}, tun, "", settings, "linux")
		if err != nil {
			t.Fatal(err)
		}
		profile.ProtectMixedNames(cfg)
		return cfg["route"].(map[string]any)["rules"].([]any)
	}
	// The local-only replay must be identical. Only the original tail gains
	// a TUN guard immediately before the final domain rule.
	want := compile(false)
	guard := unknownTUNProcess(map[string]any{"domain_suffix": []string{"office.test"}})
	want = slices.Insert(want, len(want)-1, any(guard))
	if got := compile(true); !reflect.DeepEqual(got, want) {
		t.Fatalf("mixed replay changed: %#v", got)
	}
}

func TestOnlySelectedProcessTUN(t *testing.T) {
	for _, tc := range []struct{ platform, selector, value string }{
		{"windows", "process_name", "My Game.exe"},
		{"linux", "process_path", "/opt/My Game/game"},
	} {
		t.Run(tc.platform, func(t *testing.T) {
			settings := profile.ConnectionSettings{RouteMode: "rules", Rules: []profile.RouteRule{
				{Type: "domain", Value: "blocked.test", Action: "block"},
				{Type: "process", Value: tc.value, Action: "proxy"},
				{Type: "protocol", Value: "tcp", Action: "direct"},
				{Type: "protocol", Value: "udp", Action: "direct"},
			}}
			cfg, err := profile.BuildConfigForOS(map[string]any{"tag": "proxy"}, true, "", settings, tc.platform)
			if err != nil {
				t.Fatal(err)
			}
			profile.ProtectMixedNames(cfg)
			want := []any{
				map[string]any{"action": "sniff"},
				map[string]any{"action": "hijack-dns", "protocol": "dns"},
				map[string]any{"action": "reject", "domain_suffix": []string{"blocked.test"}},
				map[string]any{"action": "route", "outbound": "proxy", tc.selector: []string{tc.value}},
			}
			for _, network := range []string{"tcp", "udp"} {
				want = append(want, unknownProcessOn(tc.platform, map[string]any{"network": network}),
					map[string]any{"action": "route", "outbound": "direct", "network": network})
			}
			route := cfg["route"].(map[string]any)
			if route["final"] != "proxy" || !reflect.DeepEqual(route["rules"], want) {
				t.Fatalf("unexpected routes: %#v", route)
			}
			dns := cfg["dns"].(map[string]any)
			if dns["final"] != "remote" || !reflect.DeepEqual(dns["rules"], want[2:3]) {
				t.Fatalf("unexpected DNS: %#v", dns)
			}
			if tc.platform == "windows" {
				guard := route["rules"].([]any)[4].(map[string]any)["rules"].([]any)[1].(map[string]any)
				known := regexp.MustCompile(guard["process_path_regex"].([]string)[0])
				for _, path := range []string{"", ":System", ":System Idle Process"} {
					if known.MatchString(path) {
						t.Fatalf("non-executable path accepted: %q", path)
					}
				}
				if !known.MatchString(`C:\Games\My Game.exe`) {
					t.Fatal("real executable rejected")
				}
			}
		})
	}
}

func TestRejectMismatchedTUNProcessPaths(t *testing.T) {
	for platform, values := range map[string][]string{
		"windows": {`C:\Games\Game.exe`, `Games\Game.exe`, "/opt/game", ":System"},
		"linux":   {"bin/game", `C:\Games\Game.exe`, "/opt/../game", "/opt/game/", "/", ".", ".."},
	} {
		for _, value := range values {
			settings := profile.ConnectionSettings{RouteMode: "rules", Rules: []profile.RouteRule{
				{Type: "process", Value: value, Action: "proxy"},
				{Type: "protocol", Value: "tcp", Action: "direct"},
			}}
			if _, err := profile.BuildConfigForOS(map[string]any{"tag": "proxy"}, true, "", settings, platform); err == nil {
				t.Errorf("%s accepted %q", platform, value)
			}
		}
	}
}

func TestDirectGameAfterSubscriptionBlock(t *testing.T) {
	for _, tc := range []struct{ platform, selector, value string }{
		{"windows", "process_name", "My Game.exe"},
		{"linux", "process_path", "/opt/My Game/game"},
	} {
		t.Run(tc.platform, func(t *testing.T) {
			settings := profile.ConnectionSettings{RouteMode: "rules", Rules: []profile.RouteRule{
				{Type: "ip", Value: "192.0.2.7", Action: "block"},
				{Type: "process", Value: tc.value, Action: "direct"},
				{Type: "protocol", Value: "tcp", Action: "proxy"},
				{Type: "protocol", Value: "udp", Action: "proxy"},
			}}
			cfg, err := profile.BuildConfigForOS(map[string]any{"tag": "proxy"}, true, "", settings, tc.platform)
			if err != nil {
				t.Fatal(err)
			}
			profile.ProtectMixedNames(cfg)
			want := []any{
				map[string]any{"action": "reject", "ip_cidr": []string{"192.0.2.7/32"}},
				map[string]any{"action": "route", "outbound": "direct", tc.selector: []string{tc.value}},
				map[string]any{"action": "route", "outbound": "proxy", "network": "tcp"},
				map[string]any{"action": "route", "outbound": "proxy", "network": "udp"},
			}
			route := cfg["route"].(map[string]any)
			rules := route["rules"].([]any)
			if route["final"] != "proxy" || len(rules) < len(want) || !reflect.DeepEqual(rules[len(rules)-len(want):], want) {
				t.Fatalf("unexpected TUN tail: %#v", route)
			}
		})
	}
}
