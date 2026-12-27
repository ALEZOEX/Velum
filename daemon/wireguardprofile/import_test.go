package wireguardprofile

import (
	"encoding/base64"
	"strings"
	"testing"
)

func TestImportDNSMustBeRemote(t *testing.T) {
	for _, tt := range []struct {
		name, dns, allowed string
		valid              bool
	}{
		{"client IPv4", "10.77.0.2", "10.77.0.0/24", false},
		{"client IPv6", "fd20:0:0:0:0:0:0:2", "::/0", false},
		{"peer", "192.0.2.1", "0.0.0.0/0", false},
		{"outside route", "10.77.1.1", "10.77.0.0/24", false},
		{"other family", "fd20::1", "0.0.0.0/0", false},
		{"same subnet", "10.77.0.1", "10.77.0.0/24", true},
		{"host route", "fd20::1", "fd20::1/128", true},
	} {
		t.Run(tt.name, func(t *testing.T) {
			text := strings.Replace(config(), "10.77.0.1, fd20::1", tt.dns, 1)
			text = strings.Replace(text, "0.0.0.0/0, ::/0", tt.allowed, 1)
			p, err := Import(text)
			if tt.valid {
				if err != nil || p == nil || len(p.DNS()) != 1 || p.DNS()[0].String() != tt.dns {
					t.Fatal("valid remote DNS not preserved")
				}
			} else if err == nil || p != nil {
				t.Fatal("invalid DNS accepted")
			}
		})
	}
}

func TestImportDNSLocalSubnetBroadcast(t *testing.T) {
	for _, tt := range []struct {
		name, address, dns, allowed string
		valid                       bool
	}{
		{"broadcast with host route", "10.77.0.2/24", "10.77.0.255", "10.77.0.255/32", false},
		{"non-octet broadcast", "10.77.0.2/26", "10.77.0.63", "0.0.0.0/0", false},
		{"last unicast", "10.77.0.2/26", "10.77.0.62", "10.77.0.0/26", true},
		{"different subnet", "10.77.0.2/26", "10.77.0.127", "10.77.0.64/26", true},
		{"point-to-point", "10.77.0.2/31", "10.77.0.3", "10.77.0.2/31", true},
		{"host address", "10.77.0.2/32", "10.77.0.255", "10.77.0.0/24", true},
	} {
		t.Run(tt.name, func(t *testing.T) {
			text := strings.NewReplacer(
				"10.77.0.2/24", tt.address,
				"10.77.0.1, fd20::1", tt.dns,
				"0.0.0.0/0, ::/0", tt.allowed,
			).Replace(config())
			p, err := Import(text)
			if tt.valid {
				if err != nil || p == nil || len(p.DNS()) != 1 || p.DNS()[0].String() != tt.dns {
					t.Fatal("valid remote DNS not preserved")
				}
			} else if err == nil || p != nil {
				t.Fatal("local subnet broadcast accepted as DNS")
			}
		})
	}
}

func TestDecodeWireGuardUTF8(t *testing.T) {
	source := strings.Replace(config(), "10.77.0.1, fd20::1", "10.77.0.1", 1)
	text := "\ufeff# Тест\r\n" + strings.ReplaceAll(source, "\n", "\r\n") + "#"
	text += strings.Repeat("x", MaxBytes-len(text))
	encode := func(source string) string {
		return Scheme + "192.0.2.1:51820/" + base64.RawURLEncoding.EncodeToString([]byte(source))
	}
	raw := encode(text)
	if _, err := Decode(raw); err != nil {
		t.Fatal(err)
	}
	for name, raw := range map[string]string{
		"oversize":                 encode(text + "x"),
		"invalid UTF-8 in comment": encode(text[:len(text)-1] + "\xff"),
		"padded":                   raw + "==",
		"truncated":                raw[:len(raw)-1],
		"nonzero padding bits":     raw[:len(raw)-1] + "B",
	} {
		t.Run(name, func(t *testing.T) {
			if p, err := Decode(raw); err == nil || p != nil {
				t.Fatal("invalid credential envelope accepted")
			}
		})
	}
}

func TestImportInterfaceBroadcast(t *testing.T) {
	for _, tt := range []struct {
		address string
		valid   bool
	}{
		{"10.77.0.255/24", false},
		{"10.77.0.63/26", false},
		{"10.77.0.62/26", true},
		{"10.77.0.63/31", true},
		{"10.77.0.255/32", true},
		{"fd20::ffff/112", true},
	} {
		t.Run(tt.address, func(t *testing.T) {
			text := strings.Replace(config(), "10.77.0.1, fd20::1", "fd20::1", 1)
			old := "10.77.0.2/24"
			if strings.Contains(tt.address, ":") {
				old = "fd20::2/128"
			}
			text = strings.Replace(text, old, tt.address, 1)
			p, err := Import(text)
			if !tt.valid {
				if err == nil || p != nil {
					t.Fatal("accepted IPv4 subnet broadcast as client address")
				}
				return
			}
			if err != nil {
				t.Fatal(err)
			}
			raw := Scheme + p.Authority() + "/" + base64.RawURLEncoding.EncodeToString([]byte(text))
			decoded, err := Decode(raw)
			if err != nil {
				t.Fatal(err)
			}
			endpoint, err := decoded.EndpointJSON("proxy")
			if err != nil || !strings.Contains(string(endpoint), `"`+tt.address+`"`) {
				t.Fatal("client address not preserved")
			}
		})
	}
}

func TestImportWireGuardLineEndings(t *testing.T) {
	source := strings.NewReplacer(
		"10.77.0.1, fd20::1", "fd20::1",
		"192.0.2.1:51820", "[2001:DB8:0::1]:51820",
		"0.0.0.0/0, ::/0", "fd20::/64",
	).Replace(strings.TrimSuffix(config(), "\n"))
	for _, tt := range []struct {
		name, ending string
		valid        bool
	}{
		{"no newline", "", true},
		{"LF", "\n", true},
		{"CRLF", "\r\n", true},
		{"truncated CRLF", "\r", false},
		{"bare CR after comment", " # comment\r", false},
		{"extension in comment", " # Jc=4\r\n", true},
		{"extension directive", "\r\nJc=4\r\n", false},
	} {
		t.Run(tt.name, func(t *testing.T) {
			data := []byte(source + tt.ending)
			raw := Scheme + "[2001:db8::1]:51820/" + base64.RawURLEncoding.EncodeToString(data)
			imported, importErr := ImportBytes(data)
			decoded, decodeErr := Decode(raw)
			if !tt.valid {
				if imported != nil || importErr == nil || decoded != nil || decodeErr == nil {
					t.Fatal("invalid profile accepted at import or restore")
				}
				return
			}
			if importErr != nil || decodeErr != nil || imported.Authority() != decoded.Authority() ||
				decoded.DNS()[0].String() != "fd20::1" || decoded.AllowedIPs()[0].String() != "fd20::/64" {
				t.Fatal("valid IPv6 profile changed at import or restore")
			}
		})
	}
}

func TestWireGuardPreservesIndependentPresharedKey(t *testing.T) {
	text := strings.Replace(config(), "10.77.0.1, fd20::1", "10.77.0.1", 1)
	p, err := Import(text)
	if err != nil {
		t.Fatal("rejected an independent shared secret")
	}
	raw := Scheme + p.Authority() + "/" + base64.RawURLEncoding.EncodeToString([]byte(text))
	restored, err := Decode(raw)
	if err != nil {
		t.Fatal("could not restore profile with independent shared secret")
	}
	endpoint, err := restored.EndpointJSON("proxy")
	defer clear(endpoint)
	if err != nil || !strings.Contains(string(endpoint), `"pre_shared_key":"`+keyText(11)+`"`) {
		t.Fatal("shared secret changed on restore")
	}
}

func TestWireGuardRejectsPublicKeyAsPresharedKey(t *testing.T) {
	for name, psk := range map[string]string{
		"client public key":  publicText(7),
		"peer public key":    publicText(9),
		"client private key": keyText(7),
	} {
		t.Run(name, func(t *testing.T) {
			text := strings.NewReplacer(
				"10.77.0.1, fd20::1", "10.77.0.1",
				keyText(11), psk,
			).Replace(config())
			payload := base64.RawURLEncoding.EncodeToString([]byte(text))
			raw := Scheme + "192.0.2.1:51820/" + payload
			imported, importErr := Import(text)
			restored, restoreErr := Decode(raw)
			if imported != nil || importErr == nil || restored != nil || restoreErr == nil {
				t.Fatal("accepted a reused key as the shared secret")
			}
			for _, secret := range []string{psk, keyText(7), payload} {
				if strings.Contains(importErr.Error(), secret) || strings.Contains(restoreErr.Error(), secret) {
					t.Fatal("credential exposed in rejection")
				}
			}
		})
	}
}
