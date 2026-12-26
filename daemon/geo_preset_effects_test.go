//go:build geo_review

package main

import (
	"encoding/json"
	"io"
	"net/netip"
	"os"
	"path/filepath"
	"regexp"
	"slices"
	"strings"
	"testing"

	"velum/daemon/geodata"
	"velum/daemon/profile"
)

func TestReviewedGeoPresetEffects(t *testing.T) {
	dir := os.Getenv("VELUM_GEO_SNAPSHOTS")
	if !filepath.IsAbs(dir) {
		t.Fatal("set VELUM_GEO_SNAPSHOTS to an absolute directory containing <commit>/geo/...")
	}
	root, err := os.OpenRoot(dir)
	if err != nil {
		t.Fatal(err)
	}
	defer root.Close()
	cache := filepath.Join(t.TempDir(), "geo")
	for _, id := range []string{"geosite:epicgames", "geosite:steam", "geosite:riot", "geosite:xbox", "geosite:playstation", "geoip:ru"} {
		entry, ok := geodata.Lookup(id)
		if !ok {
			t.Fatalf("missing catalog entry %s", id)
		}
		kind, name, _ := strings.Cut(id, ":")
		f, err := root.Open(filepath.Join(entry.Version, "geo", kind, name+".json"))
		if err != nil {
			t.Fatal(err)
		}
		raw, err := io.ReadAll(io.LimitReader(f, int64(entry.Size)+1))
		f.Close()
		if err != nil {
			t.Fatal(err)
		}
		if _, err := geodata.Import(t.Context(), cache, id, raw); err != nil {
			t.Fatalf("import %s: %v", id, err)
		}
	}

	for _, tc := range []struct {
		file  string
		games []string
	}{
		{"ru-direct.json", nil},
		{"games-proxy-ru-direct.json", []string{"epicgames", "steam"}},
		{"five-games-proxy-ru-direct.json", []string{"epicgames", "steam", "riot", "xbox", "playstation"}},
	} {
		t.Run(tc.file, func(t *testing.T) {
			data, err := os.ReadFile(filepath.Join("..", "docs", "examples", "routing", tc.file))
			if err != nil {
				t.Fatal(err)
			}
			s := profile.ConnectionSettings{DNS: "192.0.2.53", DirectDNS: "192.0.2.54"}
			if err := json.Unmarshal(data, &s); err != nil {
				t.Fatal(err)
			}
			if err := s.LoadGeo(t.Context(), cache); err != nil {
				t.Fatal(err)
			}
			cfg, err := profile.BuildConfigWithOutbound(map[string]any{"tag": "proxy"}, false, "", s)
			if err != nil {
				t.Fatal(err)
			}
			route := cfg["route"].(map[string]any)
			sets := map[string]geodata.Set{}
			for _, row := range route["rule_set"].([]any) {
				set := row.(map[string]any)
				sets[set["tag"].(string)] = set["rules"].([]geodata.Set)[0]
			}
			dns := cfg["dns"].(map[string]any)
			remote := dns["servers"].([]any)[0].(map[string]any)
			if dns["final"] != "remote" || remote["tag"] != "remote" || remote["detour"] != "proxy" || remote["server"] != s.DNS {
				t.Fatal("intercepted DNS must use the configured remote resolver over proxy")
			}
			dnsRules := dns["rules"].([]any)
			if len(dnsRules) != len(tc.games) {
				t.Fatalf("got %d DNS overrides, want %d", len(dnsRules), len(tc.games))
			}
			for _, row := range dnsRules {
				r := row.(map[string]any)
				if r["server"] != "remote" || !strings.HasPrefix(r["rule_set"].([]string)[0], "geosite:") {
					t.Fatalf("unexpected DNS override: %v", r)
				}
			}

			// Probe the first matching inline set, without starting sing-box or resolving names.
			rules := route["rules"].([]any)
			for addr, ru := range map[string]bool{
				"2.16.20.1": true, "2001:470:5:5c::1": true,
				"192.0.2.1": false, "2001:db8::1": false,
			} {
				ip := netip.MustParseAddr(addr)
				for host, game := range map[string]string{
					"store.epicgames.com": "epicgames", "epicgames-download1.akamaized.net": "epicgames",
					"steamcommunity.com": "steam", "www.riotgames.com": "riot", "www.xbox.com": "xbox",
					"store.playstation.com": "playstation", "ordinary.example.ru": "", "": "",
				} {
					want, wantSet := "proxy", ""
					if slices.Contains(tc.games, game) {
						wantSet = "geosite:" + game
					} else if ru {
						want, wantSet = "direct", "geoip:ru"
					}
					got, matched := route["final"], ""
					for _, row := range rules[2:] { // Skip sniff and DNS hijack.
						r := row.(map[string]any)
						id := r["rule_set"].([]string)[0]
						if presetSetMatches(sets[id], host, ip) {
							got, matched = r["outbound"], id
							break
						}
					}
					if got != want || matched != wantSet {
						t.Errorf("host %q at %s: got %v (%q), want %s (%q)", host, addr, got, matched, want, wantSet)
					}
				}
			}
		})
	}
}

func presetSetMatches(set geodata.Set, host string, ip netip.Addr) bool {
	if slices.Contains(set.Domain, host) {
		return true
	}
	for _, suffix := range set.DomainSuffix {
		if host == suffix || strings.HasSuffix(host, "."+suffix) {
			return true
		}
	}
	for _, pattern := range set.DomainRegex {
		if regexp.MustCompile(pattern).MatchString(host) {
			return true
		}
	}
	for _, cidr := range set.IPCIDR {
		if netip.MustParsePrefix(cidr).Contains(ip) {
			return true
		}
	}
	return false
}
