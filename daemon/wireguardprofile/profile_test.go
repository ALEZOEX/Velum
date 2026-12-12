package wireguardprofile

import (
	"bytes"
	"crypto/ecdh"
	"encoding/base64"
	"encoding/json"
	"fmt"
	"net/netip"
	"slices"
	"strings"
	"testing"
)

// All values are deliberately synthetic, public test material.
func keyText(seed byte) string {
	return base64.StdEncoding.EncodeToString(bytes.Repeat([]byte{seed}, 32))
}

func publicText(seed byte) string {
	key, err := ecdh.X25519().NewPrivateKey(bytes.Repeat([]byte{seed}, 32))
	if err != nil {
		panic(err)
	}
	return base64.StdEncoding.EncodeToString(key.PublicKey().Bytes())
}

func config() string {
	return fmt.Sprintf(`[Interface]
PrivateKey = %s
Address = 10.77.0.2/24, fd20::2/128
DNS = 10.77.0.1, fd20::1
MTU = 1320
[Peer]
PublicKey = %s
PresharedKey = %s
Endpoint = 192.0.2.1:51820
AllowedIPs = 0.0.0.0/0, ::/0
PersistentKeepalive = 25
`, keyText(7), publicText(9), keyText(11))
}

func TestEndpointJSON(t *testing.T) {
	data := []byte("\ufeff# Тест\r\n" + strings.ReplaceAll(config(), "\n", "\r\n"))
	p, err := Parse(data)
	if err != nil {
		t.Fatal(err)
	}
	clear(data)
	result, err := p.EndpointJSON("wg-test")
	if err != nil {
		t.Fatal(err)
	}
	expected := fmt.Sprintf(`{"type":"wireguard","tag":"wg-test","system":false,"mtu":1320,"address":["10.77.0.2/24","fd20::2/128"],"private_key":"%s","peers":[{"address":"192.0.2.1","port":51820,"public_key":"%s","pre_shared_key":"%s","allowed_ips":["0.0.0.0/0","::/0"],"persistent_keepalive_interval":25}]}`, keyText(7), publicText(9), keyText(11))
	if string(result) != expected {
		t.Fatal("endpoint did not preserve the expected schema, key fields or client addresses")
	}
	clear(result)
	addresses := p.DNS()
	prefixes := p.AllowedIPs()
	if !slices.Equal(addresses, []netip.Addr{netip.MustParseAddr("10.77.0.1"), netip.MustParseAddr("fd20::1")}) || len(prefixes) != 2 {
		t.Fatal("missing DNS or routes")
	}
	clear(addresses)
	clear(prefixes)
	again, err := p.EndpointJSON("wg-test")
	if err != nil || string(again) != expected || !p.DNS()[0].IsValid() || !p.AllowedIPs()[0].IsValid() {
		t.Fatal("caller mutated profile")
	}
	for _, tag := range []string{"", "../unsafe", "wg\n", strings.Repeat("a", 64)} {
		if data, err := p.EndpointJSON(tag); err == nil || data != nil {
			t.Errorf("accepted tag %q", tag)
		}
	}
	if _, err := new(Profile).EndpointJSON("wg"); err == nil {
		t.Fatal("empty profile usable")
	}
	for _, text := range []string{fmt.Sprint(p), fmt.Sprintf("%+v", *p), fmt.Sprintf("%#v", p)} {
		if text != "<redacted WireGuard profile>" {
			t.Fatal("formatter leaked profile")
		}
	}
	if encoded, _ := json.Marshal(p); string(encoded) != "{}" {
		t.Fatal("implicit serialization exposed fields")
	}
}

func TestSplitRoutesAndDefaults(t *testing.T) {
	for _, test := range []struct{ name, input, host string }{
		{"ipv4", "198.51.100.10:1", "198.51.100.10"},
		{"ipv6", "[2001:DB8:0::1]:65535", "2001:db8::1"},
		{"domain", "Gate.VPN.Example:51820", "gate.vpn.example"},
	} {
		t.Run(test.name, func(t *testing.T) {
			input := "[interface]\n privatekey=" + keyText(7) + "\nAddress=10.0.0.2\n[PEER]\nPublicKey=" + publicText(9) +
				"\nEndpoint=" + test.input + " # input\nAllowedIPs=10.0.0.0/8\nAllowedIPs=192.168.10.0/24\nPersistentKeepalive=off"
			p, err := Parse([]byte(input))
			if err != nil {
				t.Fatal(err)
			}
			b, err := p.EndpointJSON("vpn")
			if err != nil {
				t.Fatal(err)
			}
			if !bytes.Contains(b, []byte(`"address":"`+test.host+`"`)) ||
				!bytes.Contains(b, []byte(`"address":["10.0.0.2/32"]`)) ||
				!bytes.Contains(b, []byte(`"mtu":1408`)) ||
				!bytes.Contains(b, []byte(`"allowed_ips":["10.0.0.0/8","192.168.10.0/24"]`)) ||
				bytes.Contains(b, []byte("pre_shared_key")) || bytes.Contains(b, []byte("persistent_keepalive_interval")) ||
				len(p.DNS()) != 0 {
				t.Fatal("unexpected optional fields, defaults, host or prefixes")
			}
		})
	}
}

func TestParseRejectsUnsafeInput(t *testing.T) {
	original := config()
	replace := func(before, after string) string { return strings.Replace(original, before, after, 1) }
	low := make([]byte, 32)
	low[0] = 1
	for name, bad := range map[string]string{
		"empty":                      "",
		"size":                       original + strings.Repeat("#", MaxBytes),
		"bad UTF8":                   original + "#\xff",
		"null byte":                  original + "#\x00",
		"lone CR":                    replace("[Interface]", "[Interface]\rX"),
		"key before section":         "DNS=10.0.0.1\n" + original,
		"only interface":             strings.Split(original, "[Peer]")[0],
		"wrong section":              original + "DNS=10.0.0.1",
		"extra interface":            original + "[Interface]",
		"two peers":                  original + "[Peer]",
		"unicode confusable":         replace("PrivateKey", "PrivateKey"),
		"repeated private":           replace("[Interface]", "[Interface]\nPrivateKey="+keyText(8)),
		"repeated endpoint":          original + "endpoint = vpn.example:12",
		"unknown field":              original + "SecretName=SecretValue",
		"script":                     replace("MTU = 1320", "PostUp = secret-script"),
		"include":                    original + "Include = /secret/path",
		"table":                      replace("MTU = 1320", "Table = auto"),
		"firewall":                   replace("MTU = 1320", "FwMark = 4"),
		"listen port":                replace("MTU = 1320", "ListenPort = 9999"),
		"obfuscation":                replace("MTU = 1320", "Jc = 3"),
		"mtu low":                    replace("1320", "1279"),
		"mtu high":                   replace("1320", "9001"),
		"missing private":            replace("PrivateKey = "+keyText(7), ""),
		"malformed private":          replace(keyText(7), "secret-private-key"),
		"zero private":               replace(keyText(7), keyText(0)),
		"short public":               replace(publicText(9), publicText(9)[:40]),
		"weak public":                replace(publicText(9), base64.StdEncoding.EncodeToString(low)),
		"self peer":                  replace(publicText(9), publicText(7)),
		"zero psk":                   replace(keyText(11), keyText(0)),
		"psk padding":                replace(keyText(11), keyText(11)[:43]+"!"),
		"reused private":             replace(publicText(9), keyText(7)),
		"invalid DNS":                replace("10.77.0.1", "dns.example"),
		"excess DNS":                 replace("10.77.0.1, fd20::1", "10.0.0.1,10.0.0.2,10.0.0.3,10.0.0.4,10.0.0.5,10.0.0.6,10.0.0.7,10.0.0.8,10.0.0.9"),
		"two local IPv4":             replace("fd20::2/128", "10.77.0.3"),
		"local multicast":            replace("10.77.0.2/24", "224.0.0.1"),
		"IPv6 route without address": replace(", fd20::2/128", ""),
		"host bits":                  replace("0.0.0.0/0", "192.168.1.1/24"),
		"duplicate prefix":           replace("::/0", "0.0.0.0/0"),
		"empty prefix":               replace("::/0", ""),
		"no CIDR":                    replace("::/0", "2001:db8::1"),
		"mapped prefix":              replace("::/0", "::ffff:192.0.2.1/128"),
		"missing allowed":            replace("AllowedIPs = 0.0.0.0/0, ::/0", ""),
		"missing endpoint":           replace("Endpoint = 192.0.2.1:51820", ""),
		"keepalive too high":         replace(" = 25", " = 65536"),
		"keepalive malformed":        replace(" = 25", " = +1"),
	} {
		t.Run(name, func(t *testing.T) { assertRejected(t, bad) })
	}
	for _, value := range []string{"", "[example.com]:443", "localhost:8", "0.0.0.0:1", "127.0.0.1:1", "[::1]:2", "[fe80::1%lo]:3", "[::ffff:192.0.2.1]:3", "2001:db8::1:22", "foo..example:44", "a.123:80", "256.0.0.1:3", "bad_name.example:8", "gate.example", "gate.example:0", "gate.example:65536", "gate.example: +3", "gate.example:https", "https://gate.example:443", "user@gate.example:22"} {
		t.Run("endpoint "+value, func(t *testing.T) { assertRejected(t, replace("192.0.2.1:51820", value)) })
	}
	var list strings.Builder
	for i := 0; i <= MaxAllowedIPs; i++ {
		fmt.Fprintf(&list, "10.%d.%d.0/24,", i/256, i%256)
	}
	assertRejected(t, replace("0.0.0.0/0, ::/0", strings.TrimSuffix(list.String(), ",")))
}

func assertRejected(t *testing.T, text string) {
	t.Helper()
	p, err := Parse([]byte(text))
	if err == nil || p != nil {
		t.Fatal("accepted invalid configuration")
	}
	for _, private := range []string{keyText(7), keyText(11), "SecretName", "SecretValue", "secret-", "192.0.2.1"} {
		if strings.Contains(err.Error(), private) {
			t.Fatal("error exposed configuration")
		}
	}
}

func FuzzParse(f *testing.F) {
	f.Add([]byte(config()))
	f.Add([]byte("[Interface]\nPrivateKey=invalid\n[Peer]"))
	f.Fuzz(func(t *testing.T, data []byte) {
		p, err := Parse(data)
		if err != nil {
			if p != nil {
				t.Fatal("partial result")
			}
			return
		}
		raw, err := p.EndpointJSON("wg-test")
		if err != nil || !json.Valid(raw) {
			t.Fatal("accepted input did not produce JSON")
		}
	})
}
