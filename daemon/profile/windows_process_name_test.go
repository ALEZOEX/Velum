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
