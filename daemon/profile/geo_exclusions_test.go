package profile

import (
	"encoding/json"
	"net/netip"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"

	"velum/daemon/geodata"
)

func TestGamePresetsWithOverlappingDirectSuffixes(t *testing.T) {
	for _, file := range []string{"games-proxy-ru-direct.json", "five-games-proxy-ru-direct.json"} {
		t.Run(file, func(t *testing.T) {
			data, err := os.ReadFile(filepath.Join("..", "..", "docs", "examples", "routing", file))
			if err != nil {
				t.Fatal(err)
			}
			var s ConnectionSettings
			if err := json.Unmarshal(data, &s); err != nil {
				t.Fatal(err)
			}
			s.sets = map[string]geodata.Set{
				"geoip:ru": {IPCIDR: []string{"192.0.2.0/24", "2001:db8:1::/48"}},
			}
			for _, r := range s.Rules {
				if r.Type == "geosite" {
					s.sets["geosite:"+r.Value] = geodata.Set{DomainSuffix: []string{r.Value + ".games.test"}}
				}
			}
			s.Rules = append([]RouteRule{
				{Type: "domainExact", Value: "Login.Steam.Games.Test", Action: "block"},
				{Type: "domain", Value: "cdn.steam.games.test", Action: "direct"},
			}, s.Rules...)
			s.Rules = append(s.Rules, RouteRule{Type: "domain", Value: "games.test", Action: "direct"})
			cfg, err := BuildConfigForOS(map[string]any{"tag": "proxy"}, true, "", s, "linux")
			if err != nil {
				t.Fatal(err)
			}
			if err := ApplyExclusions(cfg, []string{"steam.games.test", "office.test"}); err != nil {
				t.Fatal(err)
			}
			ProtectMixedNames(cfg)
			route := cfg["route"].(map[string]any)
			dns := cfg["dns"].(map[string]any)
			sets := map[string]geodata.Set{}
			for _, raw := range route["rule_set"].([]any) {
				set := raw.(map[string]any)
				sets[set["tag"].(string)] = set["rules"].([]geodata.Set)[0]
			}

			riotDNS, riotRoute := "direct-dns", "direct"
			if file == "five-games-proxy-ru-direct.json" {
				riotDNS, riotRoute = "remote", "proxy"
			}
			for _, tc := range []struct{ host, ip, server, outbound string }{
				{"login.steam.games.test", "2001:db8:1::1", "reject", "reject"},
				{"sub.login.steam.games.test", "2001:db8:1::1", "remote", "proxy"},
				{"img.cdn.steam.games.test", "198.51.100.1", "direct-dns", "direct"},
				{"play.riot.games.test", "2001:db8:1::1", riotDNS, riotRoute},
				{"store.epicgames.games.test", "192.0.2.1", "remote", "proxy"},
				{"other.games.test", "2001:db8:2::1", "direct-dns", "direct"},
				// Desktop exclusions and GeoIP change traffic only.
				{"mail.office.test", "2001:db8:2::1", "remote", "direct"},
				{"other.test", "2001:db8:1::1", "remote", "direct"},
				{"other.test", "2001:db8:2::1", "remote", "proxy"},
			} {
				server := firstGamePresetMatch(t, sets, dns, "server", tc.host, netip.Addr{})
				outbound := firstGamePresetMatch(t, sets, route, "outbound", tc.host, netip.MustParseAddr(tc.ip))
				if server != tc.server || outbound != tc.outbound {
					t.Errorf("%s at %s: DNS/route = %v/%v, want %s/%s", tc.host, tc.ip, server, outbound, tc.server, tc.outbound)
				}
			}
		})
	}
}

// Only evaluate the selectors used here. DNS has no destination IP.
func firstGamePresetMatch(t *testing.T, sets map[string]geodata.Set, policy map[string]any, field, host string, ip netip.Addr) any {
	t.Helper()
	for _, raw := range policy["rules"].([]any) {
		r := raw.(map[string]any)
		if r["action"] == "sniff" || r["action"] == "hijack-dns" {
			continue
		}
		var match geodata.Set
		switch {
		case r["domain"] != nil:
			match.Domain = r["domain"].([]string)
		case r["domain_suffix"] != nil:
			match.DomainSuffix = r["domain_suffix"].([]string)
		case r["rule_set"] != nil:
			match = sets[r["rule_set"].([]string)[0]]
			if !ip.IsValid() && len(match.IPCIDR) != 0 {
				t.Fatalf("IP selector in DNS: %v", r)
			}
		default:
			t.Fatalf("unexpected selector: %v", r)
		}
		hit := slices.Contains(match.Domain, host)
		for _, suffix := range match.DomainSuffix {
			hit = hit || host == suffix || strings.HasSuffix(host, "."+suffix)
		}
		for _, cidr := range match.IPCIDR {
			hit = hit || netip.MustParsePrefix(cidr).Contains(ip)
		}
		if hit {
			if r["action"] == "reject" {
				return "reject"
			}
			return r[field]
		}
	}
	return policy["final"]
}
