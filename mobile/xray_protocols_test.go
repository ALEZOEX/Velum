//go:build velum_overlay

package main

import (
	"bytes"
	"encoding/json"
	"net/netip"
	"net/url"
	"testing"

	boxtls "github.com/sagernet/sing-box/common/tls"
	"github.com/sagernet/sing-box/experimental/libbox"
	"github.com/sagernet/sing-box/option"
	singjson "github.com/sagernet/sing/common/json"
	"github.com/xtls/xray-core/app/proxyman"
	"github.com/xtls/xray-core/core"
	"github.com/xtls/xray-core/proxy/vless/outbound"
	"github.com/xtls/xray-core/transport/internet"
	"github.com/xtls/xray-core/transport/internet/reality"
	"github.com/xtls/xray-core/transport/internet/splithttp"
	"github.com/xtls/xray-core/transport/internet/tls"
	"velum/daemon/profile"
)

// URI output of the RAW/SplitHTTP fixture in app/test/xray_stream_variants_test.dart,
// with a mixed-case Host and all four combinations on the same numeric endpoint.
func TestAndroidXrayMixedCaseIdentity(t *testing.T) {
	const pin = "192.0.2.1"
	const base = "vless://00000000-0000-4000-8000-000000000001@" + pin + ":443?type="
	const secure = "&security=tls&encryption=none&sni=Front0.invalid"
	const real = "&security=reality&encryption=none&sni=Front0.invalid&fp=chrome&pbk=AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA"
	const host = "&host=Cdn.Example.invalid"
	// Match the nested query in app/test/xray_paths_fidelity_test.dart.
	const path = "/edge/%2f%252F+東京𠮷/0?x=+%20&host=other.invalid&sni=other.invalid#%23+0"
	nested := host + "&path=" + url.QueryEscape(path)
	for _, tc := range []struct {
		name, query, wantPath string
		xhttp, reality        bool
	}{
		{"TCP/TLS", "tcp" + secure, "", false, false},
		{"TCP/Reality", "tcp" + real, "", false, true},
		{"XHTTP/TLS", "xhttp" + secure + host, "/", true, false},
		{"XHTTP/Reality", "xhttp" + real + host, "/", true, true},
		{"XHTTP/TLS/nested query", "xhttp" + secure + nested, path, true, false},
		{"XHTTP/Reality/nested query", "xhttp" + real + nested, path, true, true},
	} {
		t.Run(tc.name, func(t *testing.T) {
			body, err := json.Marshal(request{
				URI:      base + tc.query + "#Server%200",
				Settings: profile.ConnectionSettings{Mode: "tun", MTU: 1400},
			})
			if err != nil {
				t.Fatal(err)
			}
			if got := endpoint(body); got != pin {
				t.Fatalf("endpoint = %q, want %q", got, pin)
			}
			r, err := parseRequest(body)
			if err != nil {
				t.Fatal(err)
			}
			if !tc.xhttp {
				cfg, err := prepareNative(r, pin)
				if err != nil {
					t.Fatal(err)
				}
				opts, err := singjson.UnmarshalExtendedContext[option.Options](libbox.BaseContext(nil), []byte(cfg))
				if err != nil {
					t.Fatal(err)
				}
				out := opts.Outbounds[0].Options.(*option.VLESSOutboundOptions)
				if out.Server != pin || out.ServerPort != 443 || out.TLS == nil || !out.TLS.Enabled || out.TLS.DisableSNI || out.TLS.Insecure {
					t.Fatal("sing-box changed the TCP endpoint, SNI or verification settings")
				}
				client, err := boxtls.NewClient(t.Context(), out.Server, *out.TLS)
				if err != nil {
					t.Fatal(err)
				}
				if got := client.ServerName(); got != "Front0.invalid" {
					t.Fatalf("sing-box TLS SNI = %q", got)
				}
				if (out.TLS.Reality != nil && out.TLS.Reality.Enabled) != tc.reality {
					t.Fatal("unexpected TCP security mode")
				}
				return
			}
			x, err := profile.ParseXHTTP(r.URI)
			if err != nil {
				t.Fatal(err)
			}
			cfg, _, err := x.AndroidConfig(netip.MustParseAddr(pin), 18080)
			if err != nil {
				t.Fatal(err)
			}
			wire, err := json.Marshal(cfg)
			if err != nil {
				t.Fatal(err)
			}
			parsed, err := core.LoadConfig("json", bytes.NewReader(wire))
			if err != nil {
				t.Fatal(err)
			}
			out := parsed.Outbound[0]
			proxy, err := out.ProxySettings.GetInstance()
			if err != nil {
				t.Fatal(err)
			}
			dest := proxy.(*outbound.Config).GetVnext()
			if dest.GetAddress().AsAddress().String() != pin || dest.GetPort() != 443 {
				t.Fatal("Xray changed the VLESS endpoint")
			}
			sender, err := out.SenderSettings.GetInstance()
			if err != nil {
				t.Fatal(err)
			}
			stream, err := internet.ToMemoryStreamConfig(sender.(*proxyman.SenderConfig).StreamSettings)
			if err != nil {
				t.Fatal(err)
			}
			transport := stream.ProtocolSettings.(*splithttp.Config)
			if got := transport.GetPath(); got != tc.wantPath {
				t.Fatalf("XHTTP path = %q, want %q", got, tc.wantPath)
			}
			if got := transport.GetHost(); got != "Cdn.Example.invalid" {
				t.Fatalf("XHTTP Host = %q", got)
			}
			if tc.reality {
				if got := reality.ConfigFromStreamSettings(stream).GetServerName(); got != "Front0.invalid" {
					t.Fatalf("Reality SNI = %q", got)
				}
			} else if c := tls.ConfigFromStreamSettings(stream).GetTLSConfig(); c.ServerName != "Front0.invalid" || c.InsecureSkipVerify {
				t.Fatal("Xray changed TLS SNI or disabled verification")
			}
		})
	}
}
