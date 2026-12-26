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
