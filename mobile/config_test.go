package main

import (
	"encoding/json"
	"strings"
	"testing"
	"velum/daemon/profile"
)

func TestAndroidConfig(t *testing.T) {
	for name, uri := range map[string]string{
		"socks":       "socks5://example.org:1080",
		"trojan":      "trojan://fake@example.org:443",
		"hy2":         "hy2://fixture@example.org:443?sni=example.org",
		"vision":      "vless://00000000-0000-4000-8000-000000000001@example.org:443?security=reality&type=tcp&sni=example.org&pbk=AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA&sid=abcd&flow=xtls-rprx-vision",
		"shadowsocks": "ss://YWVzLTEyOC1nY206Zml4dHVyZQ@example.org:8080",
		"http":        "http://example.org:8080",
		"vmess":       "vmess://00000000-0000-4000-8000-000000000001@example.org:443?type=ws&security=tls",
	} {
		t.Run(name, func(t *testing.T) {
			for _, address := range []string{"192.0.2.1", "2001:db8::1"} {
				use6 := strings.Contains(address, ":")
				body, _ := json.Marshal(request{URI: uri, Settings: profile.ConnectionSettings{Mode: "tun", MTU: 1400, IPv6: &use6}, Exclusions: []string{"example.net", "192.0.2.0/28"}})
				if endpoint(body) != "example.org" {
					t.Fatal("host parsing")
				}
				cfg, err := prepare(body, address)
				if err != nil {
					t.Fatal(err)
				}
				var o struct {
					Inbounds []struct {
						Type, Stack string
						Address     []string
						Auto        bool `json:"auto_route"`
					}
					Outbounds []struct{ Server string }
					Route     struct {
						Auto  bool `json:"auto_detect_interface"`
						Rules []map[string]any
					}
				}
				if json.Unmarshal([]byte(cfg), &o) != nil || len(o.Inbounds) != 1 || o.Inbounds[0].Type != "tun" ||
					o.Inbounds[0].Auto || o.Inbounds[0].Stack != "gvisor" || !o.Route.Auto ||
					(len(o.Inbounds[0].Address) == 2) != use6 || o.Outbounds[0].Server != address ||
					len(o.Route.Rules) != 4 || o.Route.Rules[1]["action"] != "hijack-dns" ||
					o.Route.Rules[2]["outbound"] != "direct" {
					t.Fatal("unexpected mobile network configuration")
				}
			}
		})
	}
}

func TestRefuseInvalidAndroidCandidate(t *testing.T) {
	for _, body := range []string{
		`{"uri":"socks5://192.0.2.2:1080","settings":{"mode":"tun"}}`,
		`{"uri":"socks5://192.0.2.1:1080","settings":{"mode":"proxy"}}`,
		`{"uri":"socks5://192.0.2.1:1080","settings":{"mode":"tun","dns":"local"}}`,
		`{"uri":"socks5://192.0.2.1:1080","settings":{"mode":"tun","mtu":0,"rules":[{"type":"process","action":"direct","value":"browser"}]}}`,
		`{"uri":"socks5://192.0.2.1:1080","settings":{"mode":"tun","interface":"lo"}}`,
		`{"uri":"socks5://192.0.2.1:1080","settings":{"mode":"tun"},"exclusions":["bad"]}`,
	} {
		if _, err := prepare([]byte(body), "192.0.2.1"); err == nil {
			t.Fatal("unsafe request accepted")
		}
	}
}

func TestProtectFailsClosed(t *testing.T) {
	p := androidPlatform{fd: -1}
	if _, err := p.OpenTun(nil); err == nil {
		t.Fatal("missing descriptor accepted")
	}
	if !p.UsePlatformAutoDetectInterfaceControl() || p.AutoDetectInterfaceControl(8) == nil {
		t.Fatal("missing protect accepted")
	}
	p.protect = func(fd int32) bool { return fd == 12 }
	if p.AutoDetectInterfaceControl(8) == nil || p.AutoDetectInterfaceControl(12) != nil {
		t.Fatal("wrong protection result")
	}
}

func TestEndpointJNIEncoding(t *testing.T) {
	for _, host := range []string{"bad\x00host", "сервер.example", "🌐.example"} {
		body, _ := json.Marshal(request{URI: "socks5://" + host + ":1080", Settings: profile.ConnectionSettings{Mode: "tun"}})
		if endpoint(body) != "" {
			t.Fatal("invalid JNI host passed to Android")
		}
	}
}

func TestAndroidOrderedDNSConfig(t *testing.T) {
	body := []byte(`{"uri":"socks5://192.0.2.1:1080","settings":{
		"mode":"tun","routeMode":"rules","directDns":"https://[2001:db8::1]/direct",
		"rules":[{"type":"domain","action":"block","value":"blocked.order.test"},
		         {"type":"domain","action":"proxy","value":"private.order.test"},
		         {"type":"domain","action":"direct","value":"order.test"}]}}`)
	// prepare also validates the complete Android config with libbox.
	config, err := prepare(body, "192.0.2.1")
	if err != nil {
		t.Fatal(err)
	}
	var result struct {
		DNS struct {
			Rules []struct{ Action, Server string }
		}
	}
	if err = json.Unmarshal([]byte(config), &result); err != nil {
		t.Fatal(err)
	}
	rules := result.DNS.Rules
	if len(rules) != 3 || rules[0].Action != "reject" || rules[0].Server != "" ||
		rules[1].Server != "remote" || rules[2].Server != "direct-dns" {
		t.Fatalf("unexpected Android DNS precedence: %+v", rules)
	}
}
