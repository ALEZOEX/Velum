package wireguardprofile

import (
	"encoding/base64"
	"strings"
	"testing"

	"velum/daemon/profile"
)

func TestAndroidWireGuardAdmission(t *testing.T) {
	const authority = "192.0.2.1:51820"
	text := strings.Replace(config(), "10.77.0.1, fd20::1", "10.77.0.1", 1)
	text = strings.Replace(text, "0.0.0.0/0, ::/0", "10.77.0.0/24", 1)
	payload := base64.RawURLEncoding.EncodeToString([]byte(text))
	raw := Scheme + authority + "/" + payload
	settings := profile.ConnectionSettings{Mode: "tun"}
	const ip = "192.0.2.1"
	if _, err := BuildAndroidConfig(raw, ip, settings, nil); err != nil {
		t.Fatal(err)
	}
	disabled := false
	for name, s := range map[string]profile.ConnectionSettings{
		"missing mode": {},
		"proxy mode":   {Mode: "proxy"},
		"IPv4 only":    {Mode: "tun", IPv6: &disabled},
		"interface":    {Mode: "tun", Interface: "lo"},
		"fragment":     {Mode: "tun", Fragment: true},
		"process":      {Mode: "tun", RouteMode: "rules", Rules: []profile.RouteRule{{Type: "process", Action: "block", Value: "test"}}},
		"direct":       {Mode: "tun", RouteMode: "rules", Rules: []profile.RouteRule{{Type: "domain", Action: "direct", Value: "test.example"}}},
	} {
		t.Run(name, func(t *testing.T) {
			if cfg, err := BuildAndroidConfig(raw, ip, s, nil); err == nil || cfg != nil {
				t.Fatal("unsafe WireGuard settings accepted")
			}
		})
	}
	for _, tt := range []struct {
		name, uri, pinned string
		exclusions        []string
	}{
		{"exclusion", raw, ip, []string{"test.example"}},
		{"changed peer", strings.Replace(raw, ip, "192.0.2.2", 1), ip, nil},
		{"changed port", strings.Replace(raw, ":51820", ":53", 1), ip, nil},
		{"edited payload", raw + "=", ip, nil},
		{"pin mismatch", raw, "192.0.2.2", nil},
		{"mapped alias", raw, "::ffff:192.0.2.1", nil},
		{"not numeric", raw, "test.example", nil},
	} {
		t.Run(tt.name, func(t *testing.T) {
			cfg, err := BuildAndroidConfig(tt.uri, tt.pinned, settings, tt.exclusions)
			if err == nil || cfg != nil {
				t.Fatal("unsafe WireGuard request accepted")
			}
			for _, secret := range []string{payload, keyText(7), keyText(11)} {
				if strings.Contains(err.Error(), secret) {
					t.Fatal("credential in WireGuard validation error")
				}
			}
		})
	}
}
