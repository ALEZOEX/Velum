package profile_test

import (
	"net/netip"
	"reflect"
	"strings"
	"testing"

	"velum/daemon/profile"
)

func TestVLESSDisplayLabelDoesNotChangeConnection(t *testing.T) {
	// Flutter keeps the original URI for direct imports and escapes literal
	// percent signs when translating Xray JSON names to VLESS fragments.
	const query = "&security=tls&sni=Front.invalid&fp=chrome&alpn=h2%2Chttp%2F1.1&encryption=none"
	tcp := strings.Replace(link, "xhttp", "tcp", 1) + query + "&flow=xtls-rprx-vision"
	xhttp := link + query + "&host=cdn.invalid&mode=packet-up&path=%2Fa%2520%23b"
	desktop := func(t *testing.T, raw string) map[string]any {
		t.Helper()
		p, err := profile.ParseXHTTP(raw)
		if err != nil || !profile.IsXHTTP(raw) {
			t.Fatalf("XHTTP selection or parsing failed: %v", err)
		}
		cfg, err := p.DesktopConfig(netip.MustParseAddr("192.0.2.1"), 18080, "test", "")
		if err != nil {
			t.Fatal(err)
		}
		return cfg["outbounds"].([]any)[0].(map[string]any)
	}
	wantTCP, err := profile.Outbound(tcp)
	if err != nil {
		t.Fatal(err)
	}
	wantXHTTP := desktop(t, xhttp)
	stream := wantXHTTP["streamSettings"].(map[string]any)
	if stream["tlsSettings"].(map[string]any)["serverName"] != "Front.invalid" ||
		stream["xhttpSettings"].(map[string]any)["path"] != "/a%20#b" {
		t.Fatal("SNI or escaped path changed")
	}
	for _, label := range []string{"North%201", "North%25201", "Nord%23%25", "Север #1 100%&sni=other.invalid"} {
		t.Run(label, func(t *testing.T) {
			got, err := profile.Outbound(tcp + "#" + label)
			if err != nil || !reflect.DeepEqual(got, wantTCP) {
				t.Errorf("label changed TCP settings: %v", err)
			}
			if !reflect.DeepEqual(desktop(t, xhttp+"#"+label), wantXHTTP) {
				t.Error("label changed XHTTP settings")
			}
		})
	}
}

func TestVLESSDisplayLabelPreservesValidation(t *testing.T) {
	for _, query := range []string{"&security=tls&sni=front%ZZ.invalid#100%", "#" + strings.Repeat("x", 16384)} {
		if _, err := profile.Outbound(strings.Replace(link, "xhttp", "tcp", 1) + query); err == nil {
			t.Error("TCP accepted invalid link")
		}
		if _, err := profile.ParseXHTTP(link + query); err == nil {
			t.Error("XHTTP accepted invalid link")
		}
	}
}
