package profile_test

import (
	"net/netip"
	"reflect"
	"strings"
	"testing"

	"velum/daemon/profile"
)

const link = "vless://00000000-0000-4000-8000-000000000001@origin.invalid:8443?type=xhttp"

func TestParseXHTTP(t *testing.T) {
	for _, raw := range []string{link, strings.Replace(link, "xhttp", "splithttp", 1)} {
		p, err := profile.ParseXHTTP(raw)
		if !profile.IsXHTTP(raw) || err != nil || p.Server != "origin.invalid" || p.Port != 8443 {
			t.Fatalf("endpoint unavailable without DNS: %v", err)
		}
	}
	for _, tc := range []struct{ name, raw string }{
		{"wrong protocol", strings.Replace(link, "vless", "trojan", 1)},
		{"wrong transport", strings.Replace(link, "xhttp", "ws", 1)},
		{"invalid UUID", strings.Replace(link, "8000", "xyz", 1)},
		{"repeated transport", link + "&type=tcp"},
		{"repeated SNI", link + "&sni=a&sni=b"},
		{"ambiguous aliases", link + "&security=tls&sni=one.invalid&serverName=two.invalid"},
		{"empty Reality SNI", link + "&security=reality&sni=&peer=&pbk=AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA"},
		{"bad query escaping", link + "&host=%ZZ"},
		{"unknown parameter", link + "&insecure=1"},
		{"unknown mode", link + "&mode=other"},
		{"Vision flow", link + "&security=tls&flow=xtls-rprx-vision"},
		{"missing Reality SNI", link + "&security=reality&pbk=AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			if _, err := profile.ParseXHTTP(tc.raw); err == nil {
				t.Fatal("invalid XHTTP link accepted")
			}
		})
	}
}

func TestXHTTPProfile_AndroidConfig(t *testing.T) {
	for _, tc := range []struct{ name, query, security, sni, pin string }{
		{"compact alias with empty flow", "security=tls&serverName=tls.invalid&flow=", "tls", "tls.invalid", "192.0.2.3"},
		{"default SNI", "security=tls", "tls", "origin.invalid", "192.0.2.1"},
		{"peer", "security=tls&peer=peer.invalid", "tls", "peer.invalid", "2001:db8::1"},
		{"explicit SNI", "security=tls&sni=tls.invalid&peer=peer.invalid", "tls", "tls.invalid", "192.0.2.2"},
		{"TLS alias", "security=tls&serverName=tls.invalid&peer=peer.invalid", "tls", "tls.invalid", "192.0.2.3"},
		{"empty SNI", "security=tls&sni=&server_name=&peer=", "tls", "origin.invalid", "2001:db8::2"},
		{"empty SNI with peer", "security=tls&sni=&PEER=peer.invalid", "tls", "peer.invalid", "192.0.2.4"},
		{"Reality alias", "security=reality&sni=&server_name=front.invalid&pbk=AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA", "reality", "front.invalid", "2001:db8::3"},
		{"Reality", "security=reality&sni=front.invalid&pbk=AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA&sid=abcd", "reality", "front.invalid", "2001:db8::2"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			p, err := profile.ParseXHTTP(link + "&host=cdn.invalid&path=%2Fa%2Fb&mode=packet-up&" + tc.query)
			if err != nil {
				t.Fatal(err)
			}
			pin := netip.MustParseAddr(tc.pin)
			cfg, socks, err := p.AndroidConfig(pin, 18080)
			if err != nil {
				t.Fatal(err)
			}
			in := cfg["inbounds"].([]any)[0].(map[string]any)
			auth := in["settings"].(map[string]any)
			account := auth["accounts"].([]any)[0].(map[string]any)
			if in["listen"] != "127.0.0.1" || in["port"] != 18080 || in["protocol"] != "socks" ||
				auth["auth"] != "password" || auth["udp"] != true || len(account["pass"].(string)) != 64 ||
				socks["password"] != account["pass"] || socks["username"] != account["user"] ||
				socks["server"] != in["listen"] || socks["server_port"] != in["port"] ||
				socks["version"] != "5" || socks["bind_interface"] != nil || cfg["log"].(map[string]any)["loglevel"] != "none" {
				t.Fatal("incorrect local SOCKS bridge")
			}
			out := cfg["outbounds"].([]any)[0].(map[string]any)
			peer := out["settings"].(map[string]any)["vnext"].([]any)[0].(map[string]any)
			stream := out["streamSettings"].(map[string]any)
			transport := stream["xhttpSettings"].(map[string]any)
			if peer["address"] != tc.pin || peer["port"] != 8443 || stream["sockopt"] != nil ||
				stream["network"] != "xhttp" || stream["security"] != tc.security ||
				stream[tc.security+"Settings"].(map[string]any)["serverName"] != tc.sni ||
				transport["host"] != "cdn.invalid" || transport["path"] != "/a/b" || transport["mode"] != "packet-up" {
				t.Fatal("transport address, TLS identity or HTTP parameters changed")
			}
			desktop, err := p.DesktopConfig(pin, 18080, socks["password"].(string), "")
			if err != nil || !reflect.DeepEqual(cfg["outbounds"], desktop["outbounds"]) ||
				!reflect.DeepEqual(cfg["inbounds"], desktop["inbounds"]) {
				t.Fatalf("desktop and Android disagree: %v", err)
			}
			_, second, err := p.AndroidConfig(pin, 18080)
			if err != nil || socks["password"] == second["password"] {
				t.Fatal("bridge password was not rotated")
			}
		})
	}
}

func TestAndroidXHTTPRequiresValidPinAndPort(t *testing.T) {
	p, err := profile.ParseXHTTP(link)
	if err != nil {
		t.Fatal(err)
	}
	for _, value := range []string{"", "0.0.0.0", "::", "::ffff:0.0.0.0", "ff02::1", "fe80::1%lo", "172.28.0.2", "fdfe:7665:6c75::1"} {
		pin, _ := netip.ParseAddr(value)
		if x, s, err := p.AndroidConfig(pin, 8080); err == nil || x != nil || s != nil {
			t.Fatalf("unsafe pin accepted: %q", value)
		}
	}
	for _, port := range []int{0, -1, 65536} {
		if _, _, err := p.AndroidConfig(netip.MustParseAddr("192.0.2.1"), port); err == nil {
			t.Fatalf("invalid bridge port accepted: %d", port)
		}
	}
	literal, err := profile.ParseXHTTP(strings.Replace(link, "origin.invalid", "192.0.2.1", 1))
	if err != nil {
		t.Fatal(err)
	}
	if _, _, err := literal.AndroidConfig(netip.MustParseAddr("192.0.2.2"), 8080); err == nil {
		t.Fatal("pin replaced an explicit IP address")
	}
}
