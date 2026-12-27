package main

import (
	"bytes"
	"crypto/ecdh"
	"encoding/base64"
	"fmt"
	"strings"
	"testing"

	"velum/daemon/geodata"
	"velum/daemon/wireguardprofile"
)

// Public, synthetic test material only.
func wgFixture(t *testing.T, authority string) string {
	t.Helper()
	encode := base64.StdEncoding.EncodeToString
	peer, err := ecdh.X25519().NewPrivateKey(bytes.Repeat([]byte{9}, 32))
	if err != nil {
		t.Fatal(err)
	}
	return fmt.Sprintf("[Interface]\nPrivateKey=%s\nAddress=10.77.0.2/32\nDNS=10.77.0.1\n[Peer]\nPublicKey=%s\nEndpoint=%s\nAllowedIPs=10.77.0.0/24\n",
		encode(bytes.Repeat([]byte{7}, 32)), encode(peer.PublicKey().Bytes()), authority)
}

func TestWireGuardRequestAmbiguity(t *testing.T) {
	const authority = "192.0.2.1:51820"
	uri := wireguardprofile.Scheme + authority + "/" + base64.RawURLEncoding.EncodeToString([]byte(wgFixture(t, authority)))
	const other = "socks5://example.org:1080"
	const settings = `{"mode":"tun","ipv6":true}`
	good := `{"uri":"` + uri + `","settings":` + settings + `}`
	if endpoint([]byte(good)) != "192.0.2.1" {
		t.Fatal("canonical WireGuard URI rejected")
	}
	selected := strings.Replace(good, `"ipv6":true`, `"ipv6":true,"geoRevision":"`+geodata.ReviewedVersion+`"`, 1)
	if r, err := parseRequest([]byte(selected)); err != nil || r.Settings.GeoRevision != geodata.ReviewedVersion {
		t.Fatal("lost reviewed catalog selection", err)
	}
	for name, body := range map[string]string{
		"alias hides WG from Android": `{"uri":"` + other + `","URI":"` + uri + `","settings":` + settings + `}`,
		"alias hides WG from Go":      `{"uri":"` + uri + `","URI":"` + other + `","settings":` + settings + `}`,
		"escaped URI":                 `{"\u0075ri":"` + strings.Replace(uri, "wireguard://", `wireguard:\/\/`, 1) + `","uri":"` + other + `","settings":` + settings + `}`,
		"unknown revision":            strings.Replace(selected, geodata.ReviewedVersion, "latest", 1),
		"repeated settings":           strings.Replace(good, `"settings"`, `"settings":{"ipv6":false},"settings"`, 1),
		"case alias":                  strings.Replace(good, `"ipv6":true`, `"ipv6":false,"IPV6":true`, 1),
		"escaped duplicate":           strings.Replace(good, `"ipv6":true`, `"ipv6":false,"ipv\u0036":true`, 1),
		"hidden exclusions":           strings.Replace(good, `"settings"`, `"exclusions":["test.example"],"Exclusions":[],"settings"`, 1),
		"rule alias":                  strings.Replace(good, `"ipv6":true`, `"rules":[{"type":"domain","value":"example.org","action":"direct","Action":"proxy"}]`, 1),
	} {
		t.Run(name, func(t *testing.T) {
			if _, err := parseRequest([]byte(body)); err == nil || endpoint([]byte(body)) != "" {
				t.Fatal("accepted contradictory request fields")
			}
		})
	}
	legacy := `{"URI":"` + other + `","settings":{"mode":"tun"},"extra":"wireguard:\/\/"}`
	if endpoint([]byte(legacy)) != "example.org" {
		t.Fatal("WireGuard restrictions changed ordinary profile parsing")
	}
}
