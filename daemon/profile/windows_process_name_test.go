package profile_test

import (
	"testing"

	"velum/daemon/profile"
)

func TestWindowsTUNRejectsInvalidProcessBeforeDirectFallback(t *testing.T) {
	for _, name := range []string{".", "..", "Game.exe.", "*.exe", "Game?.exe", `"Game.exe"`, "Game|Other.exe", "Game\tApp.exe", "Game.exe\n"} {
		settings := profile.ConnectionSettings{RouteMode: "rules", Rules: []profile.RouteRule{
			{Type: "process", Value: name, Action: "proxy"},
			{Type: "protocol", Value: "tcp", Action: "direct"},
		}}
		cfg, err := profile.BuildConfigForOS(map[string]any{"tag": "proxy"}, true, "", settings, "windows")
		if err == nil || cfg != nil {
			t.Errorf("compiled invalid Windows process %q before a direct fallback", name)
		}
	}
}

func TestWindowsProcessTUNStack(t *testing.T) {
	for _, tc := range []struct {
		os, mode, action, stack string
	}{
		{"windows", "rules", "direct", "gvisor"},
		{"windows", "rules", "proxy", "gvisor"},
		{"windows", "rules", "block", "gvisor"},
		{"windows", "global", "proxy", ""},
		{"windows", "rules", "", ""},
		{"linux", "rules", "", "gvisor"},
		{"android", "rules", "", "gvisor"},
	} {
		t.Run(tc.os+"/"+tc.mode+"/"+tc.action, func(t *testing.T) {
			settings := profile.ConnectionSettings{Mode: "tun", RouteMode: tc.mode, Rules: []profile.RouteRule{
				{Type: "domain", Value: "example.org", Action: "proxy"},
			}}
			if tc.action != "" {
				settings.Rules = append(settings.Rules, profile.RouteRule{Type: "process", Value: "Game.exe", Action: tc.action})
			}
			for _, out := range []map[string]any{{"tag": "proxy"}, profile.BridgeOutbound(21408, "fixture")} {
				cfg, err := profile.BuildConfigForOS(out, true, "", settings, tc.os)
				if err != nil {
					t.Fatal(err)
				}
				inbounds := cfg["inbounds"].([]any)
				tun := inbounds[len(inbounds)-1].(map[string]any)
				if stack, exists := tun["stack"]; tun["type"] != "tun" || exists != (tc.stack != "") || exists && stack != tc.stack {
					t.Fatalf("unexpected TUN stack: %v", tun)
				}
				if tc.os == "windows" && (tun["auto_route"] != true || tun["strict_route"] != true || tun["interface_name"] != "Velum") {
					t.Fatalf("Windows route settings changed: %v", tun)
				}
				if tc.os == "linux" && tun["file_descriptor"] != 3 || tc.os == "android" && tun["auto_route"] != false {
					t.Fatalf("unexpected platform settings: %v", tun)
				}
			}
		})
	}
}
