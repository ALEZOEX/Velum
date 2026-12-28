package profile

import (
	"encoding/json"
	"maps"
	"os"
	"reflect"
	"slices"
	"testing"

	"velum/daemon/geodata"
)

func TestWindowsGamePolicyWithLauncherAndMixedNames(t *testing.T) {
	data, err := os.ReadFile("../../docs/examples/routing/five-games-proxy-ru-direct.json")
	if err != nil {
		t.Fatal(err)
	}
	s := ConnectionSettings{DNS: "192.0.2.53", DirectDNS: "192.0.2.54"}
	if err := json.Unmarshal(data, &s); err != nil {
		t.Fatal(err)
	}
	// Extend the example just above GeoIP RU. The launcher can use a CDN
	// outside GeoSite, but must still respect the earlier IP block.
	games := []string{"epicgames", "steam", "riot", "xbox", "playstation"}
	if len(s.Rules) != len(games)+1 {
		t.Fatalf("unexpected example rules: %v", s.Rules)
	}
	s.Rules = slices.Insert(s.Rules, len(games),
		RouteRule{Type: "ip", Value: "192.0.2.7", Action: "block"},
		RouteRule{Type: "process", Value: "EpicGamesLauncher.exe", Action: "proxy"},
	)
	s.sets = map[string]geodata.Set{"geoip:ru": {IPCIDR: []string{"192.0.2.0/24"}}}
	prefix := []any{map[string]any{"action": "sniff"}, map[string]any{"action": "hijack-dns", "protocol": "dns"}}
	var wantDNS []any
	for _, game := range games {
		id := "geosite:" + game
		s.sets[id] = geodata.Set{DomainSuffix: []string{game + ".example.org"}}
		prefix = append(prefix, map[string]any{"action": "route", "rule_set": []string{id}, "outbound": "proxy"})
		wantDNS = append(wantDNS, map[string]any{"action": "route", "rule_set": []string{id}, "server": "remote"})
	}
	tail := []any{
		map[string]any{"action": "reject", "ip_cidr": []string{"192.0.2.7/32"}},
		map[string]any{"action": "route", "process_name": []string{"EpicGamesLauncher.exe"}, "outbound": "proxy"},
		map[string]any{"action": "route", "rule_set": []string{"geoip:ru"}, "outbound": "direct"},
		map[string]any{"action": "route", "domain_suffix": []string{"example.org"}, "outbound": "direct"},
		map[string]any{"action": "route", "ip_cidr": []string{"192.0.2.0/24"}, "outbound": "direct"},
	}
	// Only the mixed inbound needs a remote lookup and an empty-answer
	// guard. A direct IP match must not authorize a multi-address name.
	unknown := map[string]any{"ip_cidr": []string{"0.0.0.0/0", "::/0"}, "invert": true}
	named := map[string]any{
		"type": "logical", "mode": "or", "invert": true,
		"rules": []any{map[string]any{"ip_version": 4}, map[string]any{"ip_version": 6}},
	}
	mixed := func(guard any, action string, selectors ...any) map[string]any {
		conditions := append([]any{map[string]any{"inbound": "local"}, guard}, selectors...)
		r := map[string]any{"type": "logical", "mode": "and", "rules": conditions, "action": action}
		switch action {
		case "resolve":
			r["server"] = "remote"
		case "proxy", "direct":
			r["action"], r["outbound"] = "route", action
		}
		return r
	}
	launcher := map[string]any{"process_name": []string{"EpicGamesLauncher.exe"}}
	exclusion := map[string]any{"domain_suffix": []string{"example.org"}}
	wantRoute := slices.Concat(prefix, []any{
		mixed(unknown, "resolve", launcher), mixed(unknown, "reject", launcher),
		mixed(unknown, "resolve", exclusion), mixed(unknown, "reject", exclusion),
		mixed(unknown, "resolve"), mixed(unknown, "reject"),
		mixed(named, "reject", map[string]any{"ip_cidr": []string{"192.0.2.7/32"}}),
		mixed(named, "proxy", launcher),
		mixed(named, "direct", exclusion),
		mixed(named, "proxy"),
	}, tail)
	for _, mode := range []string{"proxy", "tun"} {
		t.Run(mode, func(t *testing.T) {
			s.Mode = mode
			cfg, err := BuildConfigForOS(BridgeOutbound(21408, "fixture"), mode == "tun", "", s, "windows")
			if err != nil {
				t.Fatal(err)
			}
			if err := ApplyExclusions(cfg, []string{"example.org", "192.0.2.0/24"}); err != nil {
				t.Fatal(err)
			}
			ProtectMixedNames(cfg)
			dns := cfg["dns"].(map[string]any)
			remote := dns["servers"].([]any)[0].(map[string]any)
			out := cfg["outbounds"].([]any)[0].(map[string]any)
			if dns["final"] != "remote" || dns["independent_cache"] != true || !reflect.DeepEqual(dns["rules"], wantDNS) ||
				remote["tag"] != "remote" || remote["server"] != s.DNS || remote["detour"] != "proxy" ||
				out["tag"] != "proxy" || out["type"] != "socks" || out["server"] != "127.0.0.1" || out["server_port"] != 21408 {
				t.Fatal("expected only GeoSite DNS rules and remote DNS over the XHTTP bridge")
			}
			route := cfg["route"].(map[string]any)
			expected := wantRoute
			if mode == "tun" {
				// Only the original TUN tail gains guards. The mixed replay
				// still uses the unmodified IP block and domain rules.
				expected = slices.Clone(wantRoute[:len(wantRoute)-3])
				for _, direct := range tail[2:] {
					selector := maps.Clone(direct.(map[string]any))
					delete(selector, "action")
					delete(selector, "outbound")
					expected = append(expected, map[string]any{
						"type": "logical", "mode": "and", "action": "reject",
						"rules": []any{
							map[string]any{"inbound": "tun"},
							map[string]any{"process_path_regex": []string{"^[^:]"}, "invert": true},
							selector,
						},
					}, direct)
				}
			}
			if route["final"] != "proxy" || !reflect.DeepEqual(route["rules"], expected) {
				t.Fatalf("unexpected traffic priorities: %#v", route["rules"])
			}
			if mode == "tun" {
				in := cfg["inbounds"].([]any)[1].(map[string]any)
				if in["interface_name"] != "Velum" || in["strict_route"] != true || in["route_exclude_address"] != nil {
					t.Fatalf("direct rules must stay inside Windows TUN: %#v", in)
				}
			}
		})
	}
}
