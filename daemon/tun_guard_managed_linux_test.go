//go:build linux

package main

import (
	"context"
	"net/http"
	"net/http/httptest"
	"net/netip"
	"strings"
	"testing"
)

func TestManagedGuardPlanHTTP(t *testing.T) {
	const body = `{"uri":"vless://secret@invalid","settings":{"mode":"tun"}}`
	for _, tc := range []struct {
		name, method, token, body string
		code                      int
	}{
		{"authentication", "POST", "", body, http.StatusUnauthorized},
		{"read only plan requires POST", "GET", "Bearer token", "", http.StatusMethodNotAllowed},
		{"no mutations in API", "POST", "Bearer token", `{"enable":true}`, http.StatusBadRequest},
		{"no profile or admin service", "POST", "Bearer token", body, http.StatusBadRequest},
	} {
		t.Run(tc.name, func(t *testing.T) {
			s := &service{token: "token", state: "disconnected"}
			r := httptest.NewRequest(tc.method, "/v1/guard/plan", strings.NewReader(tc.body))
			r.Header.Set("Authorization", tc.token)
			w := httptest.NewRecorder()
			s.handler(w, r)
			if w.Code != tc.code || strings.Contains(w.Body.String(), "secret") || w.Header().Get("Cache-Control") != "no-store" {
				t.Fatalf("unexpected plan response %d: %s", w.Code, w.Body.String())
			}
		})
	}
}

func TestManagedGuardPinnedDomain(t *testing.T) {
	const uri = "hy2://password@vpn.invalid:8443?sni=front.invalid"
	const iface = "lo" // exercise interface confirmation without a network or DNS lookup
	req := ConnectRequest{URI: uri, Settings: ConnectionSettings{Mode: "tun"}}
	record := &guardRecord{Checksum: strings.Repeat("c", 64)}
	record.Active.Policy = guardPolicy{
		Endpoint: netip.MustParseAddr("198.18.0.2"), Port: 8443, Protocol: "udp",
		Interface: iface, Profile: guardProfile(uri),
	}
	pin, err := endpointFromGuard(record, req, "", "vpn.invalid")
	if err != nil {
		t.Fatal(err)
	}
	defer pin.cancel()
	if !pin.NextDNS.IsZero() || !pin.Expires.IsZero() || pin.Host != "vpn.invalid" || pin.IP != record.Active.Policy.Endpoint ||
		pin.guardChecksum != record.Checksum || len(pin.Answers) != 1 || pin.Answers[0] != pin.IP {
		t.Fatal("managed server must retain one pinned address with no DNS refresh")
	}
	req.endpoint = pin
	if !record.Active.Policy.matchesRequest(req, iface) {
		t.Fatal("approved transport was rejected")
	}
	for _, changed := range []ConnectRequest{
		{URI: strings.Replace(uri, "password", "different", 1)},
		{URI: strings.Replace(uri, "front.invalid", "other.invalid", 1)},
		{URI: uri, Settings: ConnectionSettings{Mode: "proxy"}},
	} {
		changed.endpoint = pin
		if record.Active.Policy.matchesRequest(changed, iface) {
			t.Fatal("unapproved request accepted")
		}
		if _, err := endpointFromGuard(record, changed, iface, pin.Host); err == nil {
			t.Fatal("unapproved request acquired pin")
		}
	}
	if _, err := endpointFromGuard(record, req, "another", pin.Host); err == nil {
		t.Fatal("unapproved uplink acquired pin")
	}
	for _, replacement := range []*guardRecord{nil, {Checksum: strings.Repeat("d", 64)}} {
		if err := validateGuardRequest(context.Background(), replacement, req, iface, false); err == nil || !strings.Contains(err.Error(), "изменился") {
			t.Fatal("accepted a guard removed or replaced while preparing")
		}
	}
	record.Active.Policy.Profile = ""
	if record.Active.Policy.matchesRequest(req, iface) {
		t.Fatal("manual guard accepted a domain")
	}
}

func TestManagedGuardBindingProof(t *testing.T) {
	old := guardPolicy{Endpoint: netip.MustParseAddr("198.18.0.2"), Protocol: "udp", Port: 8443, Index: 4,
		Interface: "lab0", Profile: guardProfile("uri"), Nonce: strings.Repeat("a", 32)}
	expected := guardSelection{Index: 7, Group: 65536, Session: strings.Repeat("b", 32)}
	after := old
	after.Nonce = strings.Repeat("c", 32)
	after.Tun = &expected
	var r guardRecord
	r.Active.Policy = after
	if !after.valid() || !confirmedGuardBinding(old, expected, &r) {
		t.Fatal("valid authorization refused")
	}
	for _, change := range []func(*guardPolicy){
		func(p *guardPolicy) { p.Tun = nil },
		func(p *guardPolicy) { p.Nonce = old.Nonce },
		func(p *guardPolicy) { p.Profile = guardProfile("other") },
		func(p *guardPolicy) { p.Index++ },
		func(p *guardPolicy) { p.Port++ },
		func(p *guardPolicy) { t := expected; t.Group++; p.Tun = &t },
		func(p *guardPolicy) { t := expected; t.Session = strings.Repeat("d", 32); p.Tun = &t },
	} {
		r.Active.Policy = after
		change(&r.Active.Policy)
		if confirmedGuardBinding(old, expected, &r) {
			t.Fatal("wrong session or changed transport accepted")
		}
	}
	for _, s := range []string{"opaque", strings.Repeat("0", 63), strings.Repeat("A", 64)} {
		after.Profile = s
		if after.valid() {
			t.Fatal("accepted malformed managed profile digest")
		}
	}
}
