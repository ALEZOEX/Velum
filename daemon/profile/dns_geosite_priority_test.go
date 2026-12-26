package profile

import (
	"net/netip"
	"reflect"
	"testing"

	"velum/daemon/geodata"
)

func TestDNSExactExceptionAcrossGeoSiteAndTrafficRules(t *testing.T) {
	exact := RouteRule{Type: "domainExact", Value: "Login.Site.Test", Action: "proxy"}
	site := RouteRule{Type: "geosite", Value: "steam", Action: "block"}
	for _, tc := range []struct {
		name          string
		first, second RouteRule
		loginDNS      string
	}{
		{"exception first", exact, site, "remote"},
		{"GeoSite first", site, exact, "reject"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			settings := ConnectionSettings{
				RouteMode: "rules",
				Rules: []RouteRule{
					{Type: "port", Value: "440-450", Action: "block"},
					tc.first,
					{Type: "protocol", Value: "udp", Action: "proxy"},
					tc.second,
					{Type: "domain", Value: "site.test", Action: "direct"},
				},
				sets: map[string]geodata.Set{
					"geosite:steam": {DomainSuffix: []string{"login.site.test"}},
				},
			}
			cfg, err := BuildConfigForOS(map[string]any{"tag": "proxy"}, true, "", settings, "android")
			if err != nil {
				t.Fatal(err)
			}
			route := cfg["route"].(map[string]any)
			rules := route["rules"].([]any)[2:]
			want := []any{
				map[string]any{"port_range": []string{"440:450"}, "action": "reject"},
				map[string]any{"domain": []string{"login.site.test"}, "action": "route", "outbound": "proxy"},
				map[string]any{"network": "udp", "action": "route", "outbound": "proxy"},
				map[string]any{"rule_set": []string{"geosite:steam"}, "action": "reject"},
				map[string]any{"domain_suffix": []string{"site.test"}, "action": "route", "outbound": "direct"},
			}
			if tc.first == site {
				want[1], want[3] = want[3], want[1]
			}
			if !reflect.DeepEqual(rules, want) {
				t.Errorf("traffic order = %#v, want %#v", rules, want)
			}

			// A traffic-only match must not change the first DNS match.
			dns := cfg["dns"].(map[string]any)
			for host, server := range map[string]string{
				"login.site.test":     tc.loginDNS,
				"cdn.login.site.test": "reject",
				"other.site.test":     "direct-dns",
				"outside.test":        "remote",
			} {
				if got := firstGamePresetMatch(t, settings.sets, dns, "server", host, netip.Addr{}); got != server {
					t.Errorf("DNS for %s = %v, want %s", host, got, server)
				}
			}
		})
	}
}
