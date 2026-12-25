package main

import (
	"bytes"
	"crypto/ecdh"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"

	"velum/daemon/wireguardprofile"
)

func desktopWireGuardFixture(t *testing.T, authority string) (string, string, []string) {
	t.Helper()
	encode := base64.StdEncoding.EncodeToString
	priv, psk := encode(bytes.Repeat([]byte{7}, 32)), encode(bytes.Repeat([]byte{5}, 32))
	peer, err := ecdh.X25519().NewPrivateKey(bytes.Repeat([]byte{9}, 32))
	if err != nil {
		t.Fatal(err)
	}
	pub := encode(peer.PublicKey().Bytes())
	text := fmt.Sprintf("[Interface]\nPrivateKey=%s\nAddress=10.77.0.2/32\nDNS=10.77.0.1\n[Peer]\nPublicKey=%s\nPresharedKey=%s\nEndpoint=%s\nAllowedIPs=10.77.0.0/24\n", priv, pub, psk, authority)
	raw := wireguardprofile.Scheme + authority + "/" + base64.RawURLEncoding.EncodeToString([]byte(text))
	return raw, text, []string{priv, pub, psk}
}

func TestWireGuardDesktop(t *testing.T) {
	authority := "[2001:db8::1]:51820"
	raw, text, keys := desktopWireGuardFixture(t, authority)
	s := service{token: "test"}
	rejectSecrets := func(output string) {
		t.Helper()
		for _, secret := range append(keys, raw) {
			if strings.Contains(output, secret) {
				t.Fatal("secret in response/log")
			}
		}
	}
	for _, tc := range []struct {
		config string
		status int
	}{
		{text, 200}, {text + "PostUp = false\n", 400}, {strings.Replace(text, authority, "wg.example.test:51820", 1), 400},
		{strings.Replace(text, "DNS=", "#DNS=", 1), 400}, {strings.Replace(text, "DNS=10.77.0.1", "DNS=192.0.2.1", 1), 400},
		{strings.Replace(text, "DNS=10.77.0.1", "DNS=10.77.0.1,10.77.0.2", 1), 400},
	} {
		body, _ := json.Marshal(map[string]string{"config": tc.config})
		r := httptest.NewRequest(http.MethodPost, "/v1/wireguard", bytes.NewReader(body))
		w := httptest.NewRecorder()
		s.handler(w, r)
		if w.Code != 401 {
			t.Fatal("unauthenticated import")
		}
		r.Header.Set("Authorization", "Bearer test")
		w = httptest.NewRecorder()
		s.handler(w, r)
		rejectSecrets(w.Body.String())
		if w.Code != tc.status || w.Code == 200 && strings.TrimSpace(w.Body.String()) != `{"endpoint":"[2001:db8::1]:51820"}` {
			t.Fatal("unexpected validation result", w.Code)
		}
	}
	settings := ConnectionSettings{RouteMode: "rules", Rules: []RouteRule{{Action: "block", Type: "domain", Value: "blocked.test"}}}
	cfg, err := wireguardprofile.BuildDesktopConfig(raw, true, "", settings, nil)
	if err != nil {
		t.Fatal(err)
	}
	if primaryServer(cfg) != "2001:db8::1" {
		t.Fatal("missing IPv6 endpoint")
	}
	if err := excludeTunServer(cfg, primaryServer(cfg)); err != nil {
		t.Fatal(err)
	}
	data, _ := json.Marshal(cfg)
	for _, want := range []string{`"route_exclude_address":["2001:db8::1/128"]`, `"allowed_ips":["10.77.0.0/24"]`, `"server":"10.77.0.1"`, `"detour":"proxy"`, `"final":"proxy"`, `"domain_suffix":["blocked.test"]`, `"inbound":"proxy"`} {
		if !bytes.Contains(data, []byte(want)) {
			t.Fatal("missing desktop policy", want)
		}
	}
	if bytes.Contains(data, []byte("direct")) || bytes.Contains(data, []byte("outbounds")) {
		t.Fatal("unexpected fallback")
	}
	s.logs.setSecrets(collectSecrets(cfg, raw, "local-secret"))
	s.logs.add("info", strings.Join(append(keys, raw), " "))
	for _, key := range keys {
		data, _ := base64.StdEncoding.DecodeString(key)
		literal := hex.EncodeToString(data)
		s.logs.add("error", "setup wireguard: "+literal)
		if strings.Contains(fmt.Sprint(s.logs.entries()), literal) {
			t.Fatal("hexadecimal IPC key leaked")
		}
	}
	rejectSecrets(fmt.Sprint(s.logs.entries()))
	if probeContext(t.Context(), raw)["ok"] != false {
		t.Fatal("TCP probe for WireGuard")
	}
	if _, err := endpointOutbound(strings.Replace(raw, "db8::1", "db8::2", 1)); err == nil {
		t.Fatal("forged authority accepted")
	}
	off := false
	for _, unsafe := range []ConnectionSettings{
		{IPv6: &off}, {Fragment: true},
		{RouteMode: "rules", Rules: []RouteRule{{Action: "direct", Type: "protocol", Value: "udp"}}},
	} {
		if _, err := wireguardprofile.BuildDesktopConfig(raw, true, "", unsafe, nil); err == nil {
			t.Fatal("accepted unsafe network settings")
		}
	}
	if _, err := wireguardprofile.BuildDesktopConfig(raw, false, "", settings, []string{"example.org"}); err == nil {
		t.Fatal("allowed global exclusions")
	}
}
