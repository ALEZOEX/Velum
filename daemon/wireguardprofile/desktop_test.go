package wireguardprofile

import (
	"encoding/base64"
	"encoding/json"
	"slices"
	"strings"
	"testing"

	"velum/daemon/profile"
)

func TestWireGuardDualStackSplitPolicy(t *testing.T) {
	// Both families contain overlapping prefixes and an uncovered interval.
	const routes = "10.77.0.0/25 ,\tFD20::/121, 10.77.0.0/26\t# nested\n" +
		"\tAllowedIPs\t= fd20::40/122 , 10.77.0.192/26 ,\tfd20::c0/122"
	want := []string{"10.77.0.0/25", "fd20::/121", "10.77.0.0/26", "fd20::40/122", "10.77.0.192/26", "fd20::c0/122"}
	source := strings.Replace(config(), "0.0.0.0/0, ::/0", routes, 1)
	settings := profile.ConnectionSettings{
		Mode: "tun", DNS: "192.0.2.53", DirectDNS: "local", RouteMode: "rules",
		Rules: []profile.RouteRule{{Type: "port", Value: "443", Action: "proxy"}},
	}
	for _, tc := range []struct {
		name, dns string
		valid     bool
	}{
		{"IPv4 overlap", "10.77.0.1", true},
		{"IPv6 overlap", "fd20::41", true},
		{"IPv4 gap", "10.77.0.128", false},
		{"IPv6 gap", "fd20::80", false},
		{"IPv4 last prefix", "10.77.0.193", true},
		{"IPv6 last prefix", "fd20::ff", true},
	} {
		text := strings.Replace(source, "10.77.0.1, fd20::1", tc.dns, 1)
		payload := base64.RawURLEncoding.EncodeToString([]byte(text))
		raw := Scheme + "192.0.2.1:51820/" + payload
		for _, platform := range []string{"desktop-tun", "desktop-proxy", "android"} {
			t.Run(platform+"/"+tc.name, func(t *testing.T) {
				var cfg map[string]any
				var err error
				switch platform {
				case "android":
					cfg, err = BuildAndroidConfig(raw, "192.0.2.1", settings, nil)
				case "desktop-proxy":
					proxy := settings
					proxy.Mode = "proxy"
					cfg, err = BuildDesktopConfig(raw, false, "", proxy, nil)
				case "desktop-tun":
					cfg, err = BuildDesktopConfig(raw, true, "", settings, nil)
				}
				if !tc.valid {
					if err == nil || cfg != nil {
						t.Fatal("accepted a DNS server between allowed networks")
					}
					for _, secret := range []string{payload, keyText(7), keyText(11), publicText(9)} {
						if strings.Contains(err.Error(), secret) {
							t.Fatal("credential in WireGuard policy error")
						}
					}
					return
				}
				if err != nil {
					t.Fatal("rejected a DNS server inside AllowedIPs")
				}
				checkSplitPolicy(t, cfg, tc.dns, want)
			})
		}
	}
}

func checkSplitPolicy(t *testing.T, cfg map[string]any, dns string, allowed []string) {
	t.Helper()
	type rule struct {
		Type, Mode, Action, Outbound string
		Invert                       bool
		CIDR                         []string `json:"ip_cidr"`
		Rules                        []rule
	}
	var policy struct {
		Endpoints []struct {
			Peers []struct {
				Allowed []string `json:"allowed_ips"`
			}
		}
		DNS struct {
			Final   string
			Servers []struct {
				Type, Tag, Server, Detour string
				Port                      int `json:"server_port"`
			}
		}
		Route struct {
			Final string
			Rules []rule
		}
	}
	data, err := json.Marshal(cfg)
	if err != nil || json.Unmarshal(data, &policy) != nil {
		t.Fatal("invalid WireGuard policy JSON")
	}
	if len(policy.Endpoints) != 1 || len(policy.Endpoints[0].Peers) != 1 ||
		!slices.Equal(policy.Endpoints[0].Peers[0].Allowed, allowed) {
		t.Fatal("peer AllowedIPs changed")
	}
	if cfg["outbounds"] != nil || policy.Route.Final != "proxy" || policy.DNS.Final != "remote" || len(policy.DNS.Servers) != 1 {
		t.Fatal("unexpected egress or DNS fallback")
	}
	server := policy.DNS.Servers[0]
	if server.Type != "udp" || server.Port != 53 || server.Tag != "remote" || server.Server != dns || server.Detour != "proxy" {
		t.Fatal("DNS must use the profile resolver through the peer")
	}
	rules := policy.Route.Rules
	if len(rules) != 5 || rules[0].Action != "reject" || rules[1].Action != "sniff" ||
		rules[2].Action != "hijack-dns" || rules[4].Outbound != "proxy" {
		t.Fatal("expected DNS interception before the route guard and user rule after it")
	}
	guard := rules[3]
	if guard.Type != "logical" || guard.Mode != "and" || guard.Action != "reject" || guard.Invert || len(guard.Rules) != 2 ||
		guard.Rules[0].Invert || !slices.Equal(guard.Rules[0].CIDR, []string{"0.0.0.0/0", "::/0"}) ||
		!guard.Rules[1].Invert || !slices.Equal(guard.Rules[1].CIDR, allowed) {
		t.Fatal("route guard must reject destinations outside the peer's exact AllowedIPs")
	}
}

func TestWireGuardIPv6OnlyRoutesCaptureBothFamilies(t *testing.T) {
	// The outer IPv4 peer must not grant an IPv4 route inside the tunnel.
	const allowed = "fd20::/64"
	text := strings.NewReplacer(
		"10.77.0.2/24, fd20::2/128", "fd20::2/128",
		"10.77.0.1, fd20::1", "fd20::1",
		"0.0.0.0/0, ::/0", allowed,
	).Replace(config())
	raw := Scheme + "192.0.2.1:51820/" + base64.RawURLEncoding.EncodeToString([]byte(text))
	for _, platform := range []string{"desktop", "android"} {
		t.Run(platform, func(t *testing.T) {
			build := func(s profile.ConnectionSettings) (map[string]any, error) {
				if platform == "android" {
					return BuildAndroidConfig(raw, "192.0.2.1", s, nil)
				}
				return BuildDesktopConfig(raw, true, "", s, nil)
			}
			s := profile.ConnectionSettings{
				Mode: "tun", RouteMode: "rules",
				Rules: []profile.RouteRule{{Type: "port", Value: "443", Action: "proxy"}},
			}
			cfg, err := build(s)
			if err != nil {
				t.Fatal(err)
			}
			checkSplitPolicy(t, cfg, "fd20::1", []string{allowed})
			var addresses []string
			for _, inbound := range cfg["inbounds"].([]any) {
				if in := inbound.(map[string]any); in["type"] == "tun" {
					addresses = in["address"].([]string)
				}
			}
			if !slices.Contains(addresses, "172.28.0.1/30") || !slices.Contains(addresses, "fdfe:7665:6c75::1/126") {
				t.Fatal("TUN must capture both families even with IPv6-only AllowedIPs")
			}
			s.Rules = append(s.Rules, profile.RouteRule{Type: "domain", Value: "test.example", Action: "direct"})
			if cfg, err := build(s); err == nil || cfg != nil {
				t.Fatal("accepted a direct rule after a proxy rule")
			}
		})
	}
}

func TestWireGuardEndpointSpacing(t *testing.T) {
	for _, tc := range []struct{ name, endpoint, authority string }{
		{"IPv4", "192.0.2.1 \t: 51820", "192.0.2.1:51820"},
		{"IPv6", "[2001:DB8:0::1]\t :\t51820", "[2001:db8::1]:51820"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			text := strings.NewReplacer(
				"192.0.2.1:51820", tc.endpoint,
				"10.77.0.1, fd20::1", "10.77.0.1",
				"0.0.0.0/0, ::/0", "10.77.0.1/32, fd20::/64",
			).Replace(config())
			p, err := Import(text)
			if err != nil || p.Authority() != tc.authority {
				t.Fatal("import did not return the canonical authority")
			}
			payload := base64.RawURLEncoding.EncodeToString([]byte(text))
			s := profile.ConnectionSettings{Mode: "tun", RouteMode: "rules", Rules: []profile.RouteRule{{Type: "port", Value: "443", Action: "proxy"}}}
			build := func(authority string) (map[string]any, error) {
				return BuildDesktopConfig(Scheme+authority+"/"+payload, true, "", s, nil)
			}
			cfg, err := build(tc.authority)
			if err != nil {
				t.Fatal("failed to restore imported profile")
			}
			checkSplitPolicy(t, cfg, "10.77.0.1", []string{"10.77.0.1/32", "fd20::/64"})
			if cfg, err := build(tc.endpoint); cfg != nil || err == nil {
				t.Fatal("accepted whitespace in the saved authority")
			}
		})
	}
	for _, bad := range []string{"192.0.2. 1 : 51820", "192.0.2.1 : 51 820", "[2001:db8:: 1] : 51820", "2001:db8::1 : 51820", "[192.0.2.1] : 51820", "192.0.2.1 : +1", "192.0.2.1 : \t"} {
		assertRejected(t, strings.Replace(config(), "192.0.2.1:51820", bad, 1))
	}
}
