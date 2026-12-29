package profile_test

import (
	"encoding/base64"
	"strings"
	"testing"

	"velum/daemon/profile"
)

const tlsLink = "vless://00000000-0000-4000-8000-000000000001@origin.invalid:443?security=tls&"

func TestServerNameAliases(t *testing.T) {
	for _, tc := range []struct{ query, want string }{
		{"server_name=front.invalid&flow=", "front.invalid"},
		{"sni=Front.invalid", "Front.invalid"},
		{"SNI=front.invalid&serverName=front.invalid", "front.invalid"},
		{"sni=&server_name=&PEER=peer.invalid", "peer.invalid"},
		{"sni=&serverNAME=front.invalid&peer=ignored.invalid", "front.invalid"},
		{"server_name=xn--e1afmkfd.invalid.", "xn--e1afmkfd.invalid."},
		{"serverName=2001:db8::1", "2001:db8::1"},
	} {
		out, err := profile.Outbound(tlsLink + tc.query)
		if err != nil {
			t.Errorf("%s: %v", tc.query, err)
			continue
		}
		tls := out["tls"].(map[string]any)
		if out["flow"] != nil || tls["enabled"] != true || tls["server_name"] != tc.want || tls["insecure"] != nil || out["server"] != "origin.invalid" {
			t.Errorf("%s: wrong TLS identity or physical server", tc.query)
		}
	}
}

func TestRejectAmbiguousOrInvalidSNI(t *testing.T) {
	for _, query := range []string{
		"sni=front.invalid&sni=front.invalid",
		"sni=front.invalid&SNI=other.invalid",
		"sni=front.invalid&serverName=other.invalid",
		"server_name=front.invalid&serverName=other.invalid",
		"peer=front.invalid&PEER=other.invalid",
		"sni=front.invalid&allowInsecure=1",
		"sni%7Cfp=front.invalid", "SN%C4%B0=front.invalid",
		"sni=front.invalid%00", "sni=%20front.invalid", "sni=front.invalid:443",
		"sni=user@front.invalid", "sni=*.invalid", "sni=front.invalid/path",
		"sni=front..invalid", "sni=-front.invalid", "sni=front-.invalid",
		"sni=fe80::1%25eth0", "sni=" + strings.Repeat("x", 64) + ".invalid",
		"sni=" + strings.Repeat("front.", 43) + "invalid",
	} {
		if _, err := profile.Outbound(tlsLink + query); err == nil || strings.Contains(err.Error(), "front.invalid") {
			t.Errorf("unsafe or ambiguous query accepted or echoed: %q", query)
		}
	}
}

func TestRejectInvalidVMessSNI(t *testing.T) {
	for _, field := range []string{
		`"sni":"front.invalid","serverName":"other.invalid"`,
		`"sni":"front.invalid","sni":"other.invalid"`,
		`"sni":"front.invalid","sn\u0069":"other.invalid"`,
		`"sni":"front.invalid"}{}`,
		`"SNI":"front.invalid:443"`,
		`"server_name":["front.invalid"]`,
		`"sni":123`,
	} {
		wire := `{"add":"origin.invalid","port":443,"id":"00000000-0000-4000-8000-000000000001","tls":"tls",` + field + `}`
		if _, err := profile.Outbound("vmess://" + base64.RawStdEncoding.EncodeToString([]byte(wire))); err == nil {
			t.Errorf("invalid VMess TLS identity accepted: %s", field)
		}
	}
}

func TestServerNameDoesNotEnableTLS(t *testing.T) {
	for _, raw := range []string{
		strings.Replace(tlsLink, "security=tls", "security=none", 1) + "serverName=front.invalid",
		"http://origin.invalid:80?sni=front.invalid",
		"socks5://origin.invalid:1080?sni=front.invalid",
	} {
		out, err := profile.Outbound(raw)
		if err != nil || out["tls"] != nil {
			t.Fatalf("unexpected TLS or error on a plaintext link: %v", err)
		}
	}
}
