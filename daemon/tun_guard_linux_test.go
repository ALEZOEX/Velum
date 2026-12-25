//go:build linux

package main

import (
	"crypto/sha256"
	"encoding/json"
	"fmt"
	"net"
	"net/http"
	"net/http/httptest"
	"net/netip"
	"strings"
	"testing"

	"github.com/sagernet/netlink"
	"golang.org/x/sys/unix"
)

func TestTUNGuardRequests(t *testing.T) {
	const xhttp = "vless://00000000-0000-4000-8000-000000000001@198.18.0.2:8443?type=xhttp&security=tls&sni=front.example"
	p := guardPolicy{Endpoint: netip.MustParseAddr("198.18.0.2"), Port: 8443, Interface: "lab0"}
	for _, tt := range []struct {
		link, transport string
		ok              bool
	}{
		{xhttp, "tcp", true}, {xhttp, "udp", false}, {xhttp + "&alpn=h3", "udp", true}, {xhttp + "&alpn=h3", "tcp", false},
		{xhttp + "&alpn=h3,h2", "tcp", true},
		{strings.Replace(xhttp, "198.18.0.2", "vpn.example", 1), "tcp", false},
		{strings.Replace(xhttp, "198.18.0.2", "127.0.0.1", 1), "tcp", false},
		{"hy2://test@198.18.0.2:8443?sni=front.example", "udp", true},
		{"hy2://test@198.18.0.2:8443?sni=front.example", "tcp", false},
		{"socks5://198.18.0.2:8443", "tcp", true},
		{"socks5://198.18.0.2:8444", "tcp", false},
		{"socks5://198.18.0.3:8443", "tcp", false},
	} {
		p.Protocol = tt.transport
		req := ConnectRequest{URI: tt.link}
		if p.matchesRequest(req, p.Interface) {
			t.Fatal("missing transport pin accepted")
		}
		req.endpoint = &endpointPin{IP: p.Endpoint}
		if p.matchesRequest(req, p.Interface) != tt.ok || p.matchesRequest(req, "other") {
			t.Errorf("inconsistent decision for %s on %s", tt.link, tt.transport)
		}
		req.endpoint.IP = netip.MustParseAddr("198.18.0.3")
		if p.matchesRequest(req, p.Interface) {
			t.Fatal("stale pin accepted")
		}
	}
}

func TestTUNGuardIPv6Path(t *testing.T) {
	p := guardPolicy{Endpoint: netip.MustParseAddr("fd00:18::2"), Source: netip.MustParseAddr("fd00:18::1"),
		Neighbor: netip.MustParseAddr("fe80::1"), Index: 3, Interface: "lab0", Port: 8443, Protocol: "udp", Nonce: strings.Repeat("a", 32)}
	route := netlink.Route{LinkIndex: 3, Type: unix.RTN_UNICAST, Src: p.Source.AsSlice(), Gw: p.Neighbor.AsSlice()}
	if !p.matchesRoute(route) || !p.valid() {
		t.Fatal("valid pinned uplink refused")
	}
	for _, change := range []func(*netlink.Route){
		func(r *netlink.Route) { r.LinkIndex++ },
		func(r *netlink.Route) { r.Type = unix.RTN_LOCAL },
		func(r *netlink.Route) { r.Src = net.ParseIP("fd00:18::3") },
		func(r *netlink.Route) { r.Gw = net.ParseIP("fe80::2") },
		func(r *netlink.Route) { r.Gw = nil },
	} {
		altered := route
		change(&altered)
		if p.matchesRoute(altered) {
			t.Fatalf("accepted changed uplink %+v", altered)
		}
	}
	p.Neighbor = p.Endpoint
	route.Gw = nil
	if !p.matchesRoute(route) {
		t.Fatal("on-link IPv6 endpoint refused")
	}
}

func TestTUNGuardInvalidPolicyWithValidChecksum(t *testing.T) {
	r := guardRecord{Boot: "boot", Namespace: "ns", Version: 2}
	r.Active.Receipt = strings.Repeat("a", 64)
	p := guardPolicy{Endpoint: netip.MustParseAddr("198.18.0.2"), Index: 3, Interface: "lab0", Port: 8443, Protocol: "udp", Nonce: strings.Repeat("b", 32)}
	encode := func(p guardPolicy) []byte {
		record := r
		record.Active.Policy = p
		body, err := json.Marshal(record)
		if err != nil {
			t.Fatal(err)
		}
		record.Checksum = fmt.Sprintf("%x", sha256.Sum256(body))
		data, err := json.Marshal(record)
		if err != nil {
			t.Fatal(err)
		}
		return data
	}
	if rec, err := parseTUNGuard(encode(p), "ns", "boot"); err != nil || rec.Active.Policy.Tun != nil {
		t.Fatalf("valid pin: %v", err)
	}
	for _, corrupt := range []func(*guardPolicy){
		func(p *guardPolicy) { p.Nonce = strings.Repeat("z", 32) },
		func(p *guardPolicy) { p.Protocol = "sctp" },
		func(p *guardPolicy) { p.Index = -1 },
		func(p *guardPolicy) { p.Interface = "velum0" },
		func(p *guardPolicy) { p.Port = 53 },
		func(p *guardPolicy) { p.Source = p.Endpoint },
		func(p *guardPolicy) { p.Endpoint = netip.MustParseAddr("fd00::2") },
		func(p *guardPolicy) { p.Tun = &guardSelection{Index: 12, Session: strings.Repeat("a", 32)} },
	} {
		broken := p
		corrupt(&broken)
		if _, err := parseTUNGuard(encode(broken), "ns", "boot"); err == nil {
			t.Fatalf("accepted invalid policy %+v", broken)
		}
	}
}

func TestTUNGuardReadOnlyAPI(t *testing.T) {
	s := &service{token: "test"}
	for _, tc := range []struct {
		method, token string
		want          int
	}{
		{"GET", "", 401}, {"POST", "Bearer test", 405}, {"DELETE", "Bearer test", 405}, {"GET", "Bearer test", 200},
	} {
		r := httptest.NewRequest(tc.method, "/v1/guard", nil)
		r.Header.Set("Authorization", tc.token)
		w := httptest.NewRecorder()
		s.handler(w, r)
		if w.Code != tc.want || w.Header().Get("Cache-Control") != "no-store" {
			t.Fatalf("%s: got %d", tc.method, w.Code)
		}
		if tc.want == http.StatusOK {
			var data map[string]string
			if json.Unmarshal(w.Body.Bytes(), &data) != nil || len(data) != 1 {
				t.Fatal("unexpected response fields")
			}
			switch data["state"] {
			case "absent", "pinned", "selected", "stale", "unconfirmed":
			default:
				t.Fatal("unexpected guard status")
			}
		}
	}
}
