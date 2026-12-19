//go:build velum_overlay && with_wireguard && with_gvisor

package main

import (
	"encoding/base64"
	"encoding/json"
	"slices"
	"strings"
	"testing"

	"velum/daemon/profile"
	"velum/daemon/wireguardprofile"
)

func TestWireGuardEndpointImport(t *testing.T) {
	const authority = "[2001:db8::1]:51820"
	text := "\ufeff# Тест\n" + wgFixture(t, "[2001:DB8:0::1]:51820")
	if got := wireGuardEndpoint([]byte(text)); got != authority {
		t.Fatal("expected only the canonical IPv6 authority")
	}
	for name, input := range map[string]string{
		"invalid UTF-8 in comment": text + "#\xff",
		"oversize":                 text + "#" + strings.Repeat("x", wireguardprofile.MaxBytes),
		"command":                  text + "PostUp=ignored\n",
		"second peer":              text + "[Peer]\n",
		"hostname":                 wgFixture(t, "vpn.example:51820"),
		"internal peer":            wgFixture(t, "172.28.0.2:51820"),
		"DNS is peer":              wgFixture(t, "10.77.0.1:51820"),
		"no DNS":                   strings.Replace(text, "DNS=", "#DNS=", 1),
		"two resolvers":            strings.Replace(text, "DNS=", "DNS=10.77.0.3,", 1),
		"DNS outside peer routes":  strings.Replace(text, "DNS=10.77.0.1", "DNS=10.78.0.1", 1),
	} {
		t.Run(name, func(t *testing.T) {
			if wireGuardEndpoint([]byte(input)) != "" {
				t.Fatal("unsafe or malformed import yielded an endpoint")
			}
		})
	}
}

func TestWireGuardAndroidSession(t *testing.T) {
	const host = "2001:db8::1"
	const authority = "[" + host + "]:51820"
	text := wgFixture(t, authority)
	uri := wireguardprofile.Scheme + authority + "/" + base64.RawURLEncoding.EncodeToString([]byte(text))
	r := request{URI: uri, Settings: profile.ConnectionSettings{
		Mode: "tun", MTU: 1320, DNS: "192.0.2.53", DirectDNS: "local", ProxyPort: 2080,
		RouteMode: "rules", Rules: []profile.RouteRule{
			{Action: "block", Type: "domain", Value: "blocked.test"},
			{Action: "proxy", Type: "domain", Value: "private.test"},
		},
	}}
	body, err := json.Marshal(r)
	if err != nil || endpoint(body) != host {
		t.Fatal("saved URI did not yield its numeric peer")
	}
	// Android's InetAddress may expand a valid numeric IPv6 pin.
	config, bridge, err := prepareSession(body, "2001:db8:0:0:0:0:0:1", t.TempDir())
	if err != nil || bridge != nil {
		t.Fatal("expected an accepted native WireGuard candidate")
	}
	var cfg struct {
		Log       struct{ Disabled bool }
		Inbounds  []map[string]any
		Outbounds json.RawMessage
		Endpoints []struct {
			Type, Tag string
			System    bool
			Peers     []struct {
				Address string
				Port    int
				Allowed []string `json:"allowed_ips"`
			}
		}
		DNS struct {
			Final   string
			Servers []struct{ Type, Tag, Server, Detour string }
			Rules   []struct{ Action, Server string }
		}
		Route struct {
			Auto  bool `json:"auto_detect_interface"`
			Final string
			Rules []map[string]any
		}
	}
	if json.Unmarshal([]byte(config), &cfg) != nil || !cfg.Log.Disabled || len(cfg.Inbounds) != 1 ||
		cfg.Outbounds != nil || len(cfg.Endpoints) != 1 || !cfg.Route.Auto || cfg.Route.Final != "proxy" {
		t.Fatal("expected an isolated WireGuard endpoint and platform socket control")
	}
	tun := cfg.Inbounds[0]
	if tun["type"] != "tun" || tun["stack"] != "gvisor" || tun["auto_route"] != false ||
		len(tun["address"].([]any)) != 2 || tun["mtu"] != float64(1320) {
		t.Fatal("Android must capture both families even with IPv4-only AllowedIPs")
	}
	for _, field := range []string{"listen", "listen_port", "interface_name", "strict_route", "file_descriptor",
		"iproute2_table_index", "iproute2_rule_index", "include_uid", "exclude_uid", "route_exclude_address"} {
		if _, ok := tun[field]; ok {
			t.Errorf("desktop TUN option %s on Android", field)
		}
	}
	ep := cfg.Endpoints[0]
	if ep.System || ep.Type != "wireguard" || ep.Tag != "proxy" || len(ep.Peers) != 1 ||
		ep.Peers[0].Address != host || ep.Peers[0].Port != 51820 || !slices.Equal(ep.Peers[0].Allowed, []string{"10.77.0.0/24"}) {
		t.Fatal("peer, userspace or split-route policy changed")
	}
	if cfg.DNS.Final != "remote" || len(cfg.DNS.Servers) != 1 || len(cfg.DNS.Rules) != 2 ||
		cfg.DNS.Rules[0].Action != "reject" || cfg.DNS.Rules[1].Server != "remote" {
		t.Fatal("unexpected WireGuard DNS policy")
	}
	dns := cfg.DNS.Servers[0]
	if dns.Type != "udp" || dns.Tag != "remote" || dns.Server != "10.77.0.1" || dns.Detour != "proxy" {
		t.Fatal("DNS must use the peer resolver through WireGuard")
	}
	rules := cfg.Route.Rules
	if len(rules) != 6 || rules[0]["inbound"] != "proxy" || rules[0]["action"] != "reject" ||
		rules[1]["action"] != "sniff" || rules[2]["action"] != "hijack-dns" ||
		rules[3]["action"] != "reject" || rules[4]["action"] != "reject" || rules[5]["outbound"] != "proxy" {
		t.Fatal("peer rejection, DNS interception or route ordering changed")
	}
	bad := strings.Replace(string(body), authority, "[2001:db8::2]:51820", 1)
	if endpoint([]byte(bad)) != "" {
		t.Fatal("changed authority was forwarded for resolution")
	}
	for _, pin := range []string{"2001:db8::2", "2001:db8::1%test0"} {
		if cfg, bridge, err := prepareSession(body, pin, t.TempDir()); err == nil || cfg != "" || bridge != nil {
			t.Fatal("bad pin produced a candidate")
		}
	}
}
