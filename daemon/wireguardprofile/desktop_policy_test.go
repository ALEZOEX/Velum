package wireguardprofile

import (
	"encoding/base64"
	"slices"
	"strings"
	"testing"

	"velum/daemon/profile"
)

func TestWireGuardDomainPolicySwitch(t *testing.T) {
	allowed := []string{"10.77.0.1/32", "fd20::1/128"}
	for _, tc := range []struct{ name, dns string }{
		{"IPv4", "10.77.0.1"},
		{"IPv6", "fd20::1"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			text := strings.NewReplacer(
				"10.77.0.1, fd20::1", tc.dns,
				"0.0.0.0/0, ::/0", strings.Join(allowed, ", "),
			).Replace(config())
			raw := Scheme + "192.0.2.1:51820/" + base64.RawURLEncoding.EncodeToString([]byte(text))
			const domain = "policy.example"
			s := profile.ConnectionSettings{
				Mode: "proxy", RouteMode: "global", DNS: "192.0.2.53", DirectDNS: "2001:db8::53",
				Rules: []profile.RouteRule{{Type: "domain", Value: domain, Action: "direct"}},
			}

			// A saved direct rule is dormant in global mode, including for DNS.
			cfg, err := BuildDesktopConfig(raw, false, "", s, nil)
			if err != nil {
				t.Fatal(err)
			}
			dns := cfg["dns"].(map[string]any)
			servers := dns["servers"].([]any)
			if len(dns["rules"].([]any)) != 0 || len(servers) != 1 ||
				dns["final"] != "remote" || servers[0].(map[string]any)["server"] != tc.dns {
				t.Fatal("global mode must use only the imported DNS server")
			}

			for _, r := range cfg["route"].(map[string]any)["rules"].([]any) {
				if r.(map[string]any)["outbound"] == "direct" {
					t.Fatal("global mode activated a saved direct route")
				}
			}

			s.RouteMode = "rules"
			if cfg, err := BuildDesktopConfig(raw, false, "", s, nil); err == nil || cfg != nil {
				t.Fatal("enabled a direct domain rule on the imported profile")
			}

			s.Rules[0].Action = "proxy"
			cfg, err = BuildDesktopConfig(raw, false, "", s, nil)
			if err != nil {
				t.Fatal(err)
			}
			checkSplitPolicy(t, cfg, tc.dns, allowed)
			rules := cfg["dns"].(map[string]any)["rules"].([]any)
			if len(rules) != 1 {
				t.Fatalf("got %d DNS rules, want one", len(rules))
			}
			rule := rules[0].(map[string]any)
			if rule["action"] != "route" || rule["server"] != "remote" ||
				!slices.Equal(rule["domain_suffix"].([]string), []string{domain}) {
				t.Fatal("proxy domain must resolve through the imported resolver")
			}
		})
	}
}
