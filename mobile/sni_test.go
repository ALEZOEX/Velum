package main

import (
	"encoding/base64"
	"encoding/json"
	"testing"

	"velum/daemon/profile"
)

func TestAndroidPinnedTLSIdentity(t *testing.T) {
	const uuid = "00000000-0000-4000-8000-000000000001"
	const vless = "vless://" + uuid + "@origin.invalid:443?"
	const vmess = "vmess://" + uuid + "@origin.invalid:443?"
	const https = "https://test:fixture@origin.invalid:8443?"
	const reality = "security=reality&pbk=AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA&sid=abcd&"
	legacy := func(fields string) string {
		cfg := `{"add":"origin.invalid","port":443,"id":"` + uuid + `","tls":"tls","net":"ws","host":"cdn.invalid",` + fields + `}`
		return "vmess://" + base64.RawStdEncoding.EncodeToString([]byte(cfg))
	}
	for _, tc := range []struct{ name, uri, server, want, host string }{
		{"standard VLESS", vless + "security=tls&sni=front.invalid&host=cdn.invalid&type=ws#Label", "origin.invalid", "front.invalid", "cdn.invalid"},
		{"VLESS alias", vless + "security=tls&serverName=front.invalid&host=cdn.invalid&type=ws", "origin.invalid", "front.invalid", "cdn.invalid"},
		{"empty alias fallback", vless + "security=tls&sni=&server_name=front.invalid&peer=ignored.invalid", "origin.invalid", "front.invalid", ""},
		{"empty explicit keeps origin", vless + "security=tls&sni=&peer=&type=ws&host=cdn.invalid", "origin.invalid", "origin.invalid", "cdn.invalid"},
		{"Vision", vless + reality + "flow=xtls-rprx-vision&SNI=front.invalid", "origin.invalid", "front.invalid", ""},
		{"IP-literal Vision", "vless://" + uuid + "@192.0.2.10:443?" + reality + "type=tcp&flow=xtls-rprx-vision&sni=front.invalid", "192.0.2.10", "front.invalid", ""},
		{"VMess URI", vmess + "security=tls&server_name=front.invalid", "origin.invalid", "front.invalid", ""},
		{"VMess JSON", legacy(`"sni":"","serverName":"front.invalid"`), "origin.invalid", "front.invalid", "cdn.invalid"},
		{"VMess peer", legacy(`"peer":"front.invalid"`), "origin.invalid", "front.invalid", "cdn.invalid"},
		{"VMess empty", legacy(`"sni":""`), "origin.invalid", "origin.invalid", "cdn.invalid"},
		{"Trojan", "trojan://synthetic@origin.invalid:443?ServerName=front.invalid", "origin.invalid", "front.invalid", ""},
		{"Hysteria2", "hy2://synthetic@origin.invalid:443?SNI=front%2Einvalid", "origin.invalid", "front.invalid", ""},
		{"HTTPS", https + "sni=front.invalid", "origin.invalid", "front.invalid", ""},
		{"HTTPS default", https + "sni=", "origin.invalid", "origin.invalid", ""},
	} {
		t.Run(tc.name, func(t *testing.T) {
			body, err := json.Marshal(request{URI: tc.uri, Settings: profile.ConnectionSettings{Mode: "tun", MTU: 1400}})
			if err != nil {
				t.Fatal(err)
			}
			pins := []string{"192.0.2.10", "2001:db8::10"}
			if tc.server == "192.0.2.10" {
				pins = []string{tc.server}
			}
			if got := endpoint(body); got != tc.server {
				t.Fatalf("physical endpoint changed or link rejected: %q", got)
			}
			for _, pin := range pins {
				cfg, err := prepare(body, pin)
				if err != nil {
					t.Fatal(err)
				}
				var config struct {
					Outbounds []struct {
						Server string
						TLS    struct {
							Enabled, Insecure bool
							Name              string `json:"server_name"`
							Disabled          bool   `json:"disable_sni"`
						}
						Transport struct{ Headers map[string]string }
					}
				}
				if json.Unmarshal([]byte(cfg), &config) != nil || len(config.Outbounds) == 0 {
					t.Fatal("missing Android outbound")
				}
				out := config.Outbounds[0]
				if out.Server != pin || out.TLS.Name != tc.want || !out.TLS.Enabled || out.TLS.Insecure || out.TLS.Disabled {
					t.Fatalf("want pin %q and verified TLS name %q, got %q and %q", pin, tc.want, out.Server, out.TLS.Name)
				}
				if out.Transport.Headers["Host"] != tc.host {
					t.Fatal("TLS changed the HTTP Host")
				}
			}
		})
	}
}
