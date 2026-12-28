package profile_test

import (
	"reflect"
	"slices"
	"testing"

	"velum/daemon/profile"
)

func unknownTUNProcess(selectors ...any) map[string]any {
	return map[string]any{
		"type": "logical", "mode": "and", "action": "reject",
		"rules": append([]any{
			map[string]any{"inbound": "tun"},
			map[string]any{"process_path_regex": []string{".+"}, "invert": true},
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
		{"linux", true}, {"linux", false}, {"windows", true}, {"android", true},
	} {
		cfg, err := profile.BuildConfigForOS(map[string]any{"tag": "proxy"}, tc.tun, "", settings, tc.platform)
		if err != nil {
			t.Fatal(err)
		}
		if err := profile.ApplyExclusions(cfg, []string{"other.test", "192.0.2.0/24"}); err != nil {
			t.Fatal(err)
		}
		want := slices.Clone(base)
		if tc.platform == "linux" && tc.tun {
			want = slices.Insert(want, 8, any(unknownTUNProcess(map[string]any{"ip_cidr": []string{"192.0.2.0/24"}})))
			want = slices.Insert(want, 7, any(unknownTUNProcess(map[string]any{"domain_suffix": []string{"other.test"}})))
			want = slices.Insert(want, 6, any(unknownTUNProcess(map[string]any{"port": []uint16{8080}})))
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
