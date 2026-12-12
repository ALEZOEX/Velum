package profile

import (
	"context"
	"encoding/json"
	"path/filepath"
	"strings"
	"testing"

	"velum/daemon/geodata"
)

func TestGeoOrderingAndNoStaleInput(t *testing.T) {
	s := ConnectionSettings{RouteMode: "rules", Rules: []RouteRule{
		{Type: "domain", Value: "blocked.epicgames.com", Action: "block"},
		{Type: "geosite", Value: "epicgames", Action: "proxy"},
		{Type: "geoip", Value: "ru", Action: "direct"},
		{Type: "geosite", Value: "epicgames", Action: "block"},
	}, sets: map[string]geodata.Set{
		"geosite:epicgames": {DomainSuffix: []string{"epicgames.com"}},
		"geoip:ru":          {IPCIDR: []string{"2.16.20.0/23"}},
	}}
	for _, platform := range []string{"android", "linux", "windows"} {
		cfg, err := BuildConfigForOS(map[string]any{"tag": "proxy"}, true, "", s, platform)
		if err != nil {
			t.Fatal(err)
		}
		route := cfg["route"].(map[string]any)
		if len(route["rule_set"].([]any)) != 2 {
			t.Fatal("must deduplicate sets")
		}
		header := route["rules"].([]any)
		if len(header) != 6 || header[4].(map[string]any)["outbound"] != "direct" {
			t.Fatal(header)
		}
		dns := cfg["dns"].(map[string]any)["rules"].([]any)
		if len(dns) != 3 || dns[0].(map[string]any)["action"] != "reject" || dns[1].(map[string]any)["server"] != "remote" || dns[2].(map[string]any)["action"] != "reject" {
			t.Fatal(dns)
		}
	}
	data, err := json.Marshal(s)
	if err != nil || strings.Contains(string(data), "2.16.20.0") {
		t.Fatal("inline sets leaked into persisted settings")
	}
	if err = s.LoadGeo(context.Background(), filepath.Join(t.TempDir(), "geo")); err == nil || s.sets != nil {
		t.Fatal("stale geodata")
	}
	if _, err = BuildConfigWithOutbound(map[string]any{"tag": "proxy"}, false, "", s); err == nil {
		t.Fatal("compiled without verified sets")
	}
	s.Rules[1].Value = "../../other"
	if err = s.LoadGeo(context.Background(), ""); err == nil {
		t.Fatal("unknown id")
	}
	s.RouteMode = "global"
	if err = s.LoadGeo(context.Background(), ""); err != nil {
		t.Fatal(err)
	}
}
