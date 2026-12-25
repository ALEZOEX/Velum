package profile_test

import (
	"encoding/base64"
	"net/netip"
	"slices"
	"strings"
	"testing"

	"velum/daemon/profile"
)

func TestOutboundGRPCServiceName(t *testing.T) {
	vmess := func(fields string) string {
		body := `{"add":"origin.invalid","port":443,"id":"00000000-0000-4000-8000-000000000001","net":"grpc",` + fields + `}`
		return "vmess://" + base64.RawStdEncoding.EncodeToString([]byte(body))
	}
	for _, tc := range []struct{ name, raw string }{
		{"URI", tlsLink + "type=grpc&serviceName=my%2Bservice"},
		{"VMess path", vmess(`"path":"my+service"`)},
		{"VMess serviceName", vmess(`"serviceName":"my+service"`)},
		{"VMess matching names", vmess(`"serviceName":"my+service","path":"my+service"`)},
	} {
		t.Run(tc.name, func(t *testing.T) {
			out, err := profile.Outbound(tc.raw)
			if err != nil {
				t.Fatal(err)
			}
			transport := out["transport"].(map[string]any)
			if transport["type"] != "grpc" || transport["service_name"] != "my+service" {
				t.Fatal("gRPC service name lost during import")
			}
		})
	}
	for _, tc := range []struct{ name, raw string }{
		{"default TCP", tlsLink + "serviceName=private"},
		{"WebSocket", tlsLink + "type=ws&serviceName=private"},
		{"conflicting names", vmess(`"serviceName":"private","path":"another"`)},
		{"invalid name", vmess(`"serviceName":["private"]`)},
	} {
		t.Run(tc.name, func(t *testing.T) {
			if _, err := profile.Outbound(tc.raw); err == nil || !strings.Contains(err.Error(), "serviceName") || strings.Contains(err.Error(), "private") {
				t.Fatalf("expected a redacted serviceName error, got %v", err)
			}
		})
	}
}

const realityOptions = "security=reality&server_name=front.invalid&pbk=AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA"

func TestOutboundRealityALPNAndSNI(t *testing.T) {
	raw := "vless://00000000-0000-4000-8000-000000000001@192.0.2.1:443?type=tcp&serviceName=&" + realityOptions
	out, err := profile.Outbound(raw + "&alpn=http%2F1.1")
	if err != nil {
		t.Fatal(err)
	}
	tls := out["tls"].(map[string]any)
	if tls["server_name"] != "front.invalid" || !slices.Equal(tls["alpn"].([]string), []string{"http/1.1"}) {
		t.Fatal("TCP Reality lost its explicit TLS parameters")
	}
}

func TestParseXHTTPTransportOptions(t *testing.T) {
	for _, tc := range []struct{ name, query, field string }{
		{"gRPC service", "security=tls&serviceName=private", "serviceName"},
		{"Reality HTTP/1 only", realityOptions + "&alpn=http%2F1.1", "ALPN"},
		{"Reality no HTTP/2", realityOptions + "&alpn=h3%2Cprivate", "ALPN"},
		{"dynamic TLS name", "security=tls&peer=fromMITM", "SNI"},
		{"dynamic ALPN", "security=tls&alpn=fromMITM", "ALPN"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			if _, err := profile.ParseXHTTP(link + "&" + tc.query); err == nil || !strings.Contains(err.Error(), tc.field) || strings.Contains(err.Error(), "private") {
				t.Fatalf("expected a redacted %s error, got %v", tc.field, err)
			}
		})
	}
	for _, tc := range []struct{ name, query, security string }{
		{"HTTP/2", realityOptions + "&alpn=h2", "reality"},
		{"HTTP/2 among alternatives", realityOptions + "&alpn=http%2F1.1%2Ch2", "reality"},
		{"TLS HTTP/1", "security=tls&peer=front.invalid&alpn=http%2F1.1", "tls"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			p, err := profile.ParseXHTTP(link + "&host=cdn.invalid&serviceName=&" + tc.query)
			if err != nil {
				t.Fatal(err)
			}
			cfg, err := p.DesktopConfig(netip.MustParseAddr("192.0.2.1"), 18080, "fixture", "")
			if err != nil {
				t.Fatal(err)
			}
			stream := cfg["outbounds"].([]any)[0].(map[string]any)["streamSettings"].(map[string]any)
			settings := stream[tc.security+"Settings"].(map[string]any)
			if settings["serverName"] != "front.invalid" || stream["xhttpSettings"].(map[string]any)["host"] != "cdn.invalid" {
				t.Fatal("XHTTP mixed up SNI and Host")
			}
			if tc.security == "tls" && !slices.Equal(settings["alpn"].([]string), []string{"http/1.1"}) {
				t.Fatal("TLS ALPN changed")
			}
		})
	}
}
