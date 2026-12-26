package main

import (
	"net/netip"
	"slices"
	"testing"

	"velum/daemon/profile"
)

// Build the Windows configuration on any host without consulting a resolver
// or opening a TUN. Only the selected transport address should be excluded.
func TestWindowsEndpointPin(t *testing.T) {
	for _, tc := range []struct {
		name, query, ip, prefix, sni string
	}{
		{"A with implicit SNI", "", "192.0.2.17", "192.0.2.17/32", "origin.invalid"},
		{"AAAA with explicit SNI", "?sni=cdn.invalid", "2001:db8::17", "2001:db8::17/128", "cdn.invalid"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			out, err := profile.Outbound("hy2://test@origin.invalid:443" + tc.query)
			if err != nil {
				t.Fatal(err)
			}
			pinOutboundServer(out, netip.MustParseAddr(tc.ip))
			cfg, err := profile.BuildConfigForOS(out, true, "", ConnectionSettings{}, "windows")
			if err != nil {
				t.Fatal(err)
			}
			if got := primaryServer(cfg); got != tc.ip {
				t.Fatalf("transport server = %q, want %q", got, tc.ip)
			}
			proxy := cfg["outbounds"].([]any)[0].(map[string]any)
			if got := proxy["tls"].(map[string]any)["server_name"]; got != tc.sni {
				t.Fatalf("TLS server name = %v, want %q", got, tc.sni)
			}
			checkWindowsEndpointExclusion(t, cfg, primaryServer(cfg), tc.prefix)
		})
	}
}

func TestWindowsEndpointXHTTP(t *testing.T) {
	const uri = "vless://00000000-0000-4000-8000-000000000001@origin.invalid:443?type=xhttp&security=tls"
	peer := netip.MustParseAddr("2001:db8::45")
	companion, err := xrayConfigPinned(uri, "127.0.0.1:21408", "test-password", "", peer)
	if err != nil {
		t.Fatal(err)
	}
	cfg, err := profile.BuildConfigForOS(profile.BridgeOutbound(21408, "test-password"), true, "", ConnectionSettings{}, "windows")
	if err != nil {
		t.Fatal(err)
	}
	if primaryServer(cfg) != "127.0.0.1" || companionServer(companion) != peer.String() {
		t.Fatal("expected a local SOCKS bridge and a pinned remote Xray transport")
	}
	checkWindowsEndpointExclusion(t, cfg, companionServer(companion), "2001:db8::45/128")
}

func checkWindowsEndpointExclusion(t *testing.T, cfg map[string]any, remote, want string) {
	t.Helper()
	if err := excludeTunServer(cfg, remote); err != nil {
		t.Fatal(err)
	}
	for _, raw := range cfg["inbounds"].([]any) {
		in := raw.(map[string]any)
		if in["type"] == "tun" {
			got, _ := in["route_exclude_address"].([]string)
			if !slices.Equal(got, []string{want}) {
				t.Fatalf("TUN exclusions = %v, want only %s", got, want)
			}
			return
		}
	}
	t.Fatal("missing TUN inbound")
}
