package profile

import (
	"encoding/json"
	"maps"
	"os"
	"path/filepath"
	"reflect"
	"testing"

	"velum/daemon/geodata"
)

func TestRoutingExamplesCompile(t *testing.T) {
	for _, tc := range []struct {
		file  string
		games []string
	}{
		{"ru-direct.json", nil},
		{"games-proxy-ru-direct.json", []string{"steam", "epicgames"}},
		{"five-games-proxy-ru-direct.json", []string{"epicgames", "steam", "riot", "xbox", "playstation"}},
	} {
		t.Run(tc.file, func(t *testing.T) {
			data, err := os.ReadFile(filepath.Join("..", "..", "docs", "examples", "routing", tc.file))
			if err != nil {
				t.Fatal(err)
			}
			// Import supplies routeMode and rules, leaving the user's DNS settings intact.
			s := ConnectionSettings{DNS: "192.0.2.53", DirectDNS: "192.0.2.54"}
			if err := json.Unmarshal(data, &s); err != nil {
				t.Fatal(err)
			}
			// The compiler validates IDs against the real catalog. Only set contents are synthetic.
			s.sets = map[string]geodata.Set{"geoip:ru": {IPCIDR: []string{"192.0.2.0/24"}}}
			wantRoute := []any{
				map[string]any{"action": "sniff"},
				map[string]any{"action": "hijack-dns", "protocol": "dns"},
			}
			wantDNS := []any{}
			for _, game := range tc.games {
				id := "geosite:" + game
				s.sets[id] = geodata.Set{DomainSuffix: []string{game + ".example.org"}}
				wantRoute = append(wantRoute, map[string]any{"action": "route", "rule_set": []string{id}, "outbound": "proxy"})
				wantDNS = append(wantDNS, map[string]any{"action": "route", "rule_set": []string{id}, "server": "remote"})
			}
			wantRoute = append(wantRoute, map[string]any{"action": "route", "rule_set": []string{"geoip:ru"}, "outbound": "direct"})
			build := func(platform string) (map[string]any, error) {
				return BuildConfigForOS(map[string]any{"tag": "proxy"}, true, "", s, platform)
			}
			for _, platform := range []string{"android", "linux", "windows"} {
				cfg, err := build(platform)
				if err != nil {
					t.Fatal(err)
				}
				expected := wantRoute
				if platform != "android" {
					// Even an overlapping exclusion must follow every proxy exception.
					if err := ApplyExclusions(cfg, []string{"example.org"}); err != nil {
						t.Fatal(err)
					}
					ProtectMixedNames(cfg)
					expected = append(expected, map[string]any{"action": "route", "domain_suffix": []string{"example.org"}, "outbound": "direct"})
				}
				route := cfg["route"].(map[string]any)
				if route["final"] != "proxy" || !reflect.DeepEqual(route["rules"], expected) {
					t.Errorf("%s unexpected traffic policy: %#v", platform, route)
				}
				dns := cfg["dns"].(map[string]any)
				remote := dns["servers"].([]any)[0].(map[string]any)
				if dns["final"] != "remote" || !reflect.DeepEqual(dns["rules"], wantDNS) ||
					remote["tag"] != "remote" || remote["server"] != "192.0.2.53" || remote["detour"] != "proxy" {
					t.Errorf("%s unexpected DNS policy: %#v", platform, dns)
				}
			}
			// Never silently drop an unavailable game exception above the direct IP rule.
			for id, set := range maps.Clone(s.sets) {
				delete(s.sets, id)
				if cfg, err := build("linux"); err == nil || cfg != nil {
					t.Errorf("compiled incomplete profile without %s", id)
				}
				s.sets[id] = set
			}
		})
	}
}
