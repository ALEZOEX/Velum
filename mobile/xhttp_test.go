//go:build velum_overlay

package main

import (
	"bytes"
	"encoding/json"
	"errors"
	"io"
	"net"
	"net/netip"
	"os"
	"path/filepath"
	"testing"
	"time"

	"github.com/sagernet/sing-box/experimental/libbox"
	"github.com/sagernet/sing-box/option"
	singjson "github.com/sagernet/sing/common/json"
	"github.com/xtls/xray-core/app/proxyman"
	"github.com/xtls/xray-core/core"
	"velum/daemon/profile"
)

type testSocket struct {
	fd  uintptr
	err error
}

func (s testSocket) Control(fn func(uintptr)) error {
	if s.err != nil {
		return s.err
	}
	fn(s.fd)
	return nil
}
func (testSocket) Read(func(uintptr) bool) error  { panic("not used") }
func (testSocket) Write(func(uintptr) bool) error { panic("not used") }

func TestXHTTPRequiresProtectedPinnedSocket(t *testing.T) {
	defer activeRoute.Store(nil)
	pin := netip.MustParseAddrPort("[2001:db8::1]:443")
	s := testSocket{fd: 17}
	if controlXHTTP("tcp6", pin.String(), s) == nil {
		t.Fatal("unowned dial")
	}
	for _, network := range []string{"tcp6", "udp6"} {
		var calls int
		b := xhttpBridge{route: xhttpRoute{endpoint: pin}}
		b.activate(func(fd int32) bool { calls++; return fd == 17 })
		if controlXHTTP(network, pin.String(), s) != nil || calls != 1 {
			t.Fatal("allowed dial did not call protect")
		}
		for _, other := range []string{"example.org:443", "[2001:db8::1]:444", "[2001:db8::2]:443", "127.0.0.1:443"} {
			if controlXHTTP(network, other, s) == nil || calls != 1 {
				t.Fatal("unexpected endpoint reached protect")
			}
		}
		if controlXHTTP(network, pin.String(), testSocket{fd: 29}) == nil {
			t.Fatal("unprotected socket")
		}
		if controlXHTTP(network, pin.String(), testSocket{err: errors.New("closed fd")}) == nil {
			t.Fatal("closed socket")
		}
		stale := xhttpBridge{route: xhttpRoute{endpoint: pin}}
		stale.activate(func(fd int32) bool { activeRoute.Store(&b.route); return true })
		if controlXHTTP(network, pin.String(), s) == nil {
			t.Fatal("route changed while protecting")
		}
	}
}

func xhttpBody(extra string) []byte {
	r := request{URI: "vless://00000000-0000-4000-8000-000000000001@example.org:443?security=tls&type=xhttp&path=%2Fa" + extra, Settings: profile.ConnectionSettings{Mode: "tun", MTU: 1400}}
	data, _ := json.Marshal(r)
	return data
}

// TCP uses sing-box directly, even when the Android Xray bridge is built.
func TestAndroidTCPParsedIdentity(t *testing.T) {
	for _, tc := range []struct {
		query   string
		reality bool
	}{
		{"security=tls&sni=front%2Einvalid", false},
		{"security=reality&serverName=front.invalid&pbk=AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA&sid=abcd", true},
	} {
		body, err := json.Marshal(request{
			URI:      "vless://00000000-0000-4000-8000-000000000001@origin.invalid:443?type=tcp&" + tc.query,
			Settings: profile.ConnectionSettings{Mode: "tun", MTU: 1400},
		})
		if err != nil {
			t.Fatal(err)
		}
		if endpoint(body) != "origin.invalid" {
			t.Fatal("the TLS identity replaced the TCP endpoint")
		}
		const pin = "2001:db8::1"
		cfg, bridge, err := prepareSession(body, pin, t.TempDir())
		if err != nil {
			t.Fatal(err)
		}
		if bridge != nil {
			bridge.close()
			t.Fatal("TCP unexpectedly started the XHTTP bridge")
		}
		parsed, err := singjson.UnmarshalExtendedContext[option.Options](libbox.BaseContext(nil), []byte(cfg))
		if err != nil {
			t.Fatal(err)
		}
		if len(parsed.Outbounds) == 0 {
			t.Fatal("missing sing-box outbound")
		}
		out, ok := parsed.Outbounds[0].Options.(*option.VLESSOutboundOptions)
		if !ok || out.Server != pin || out.TLS == nil || !out.TLS.Enabled || out.TLS.DisableSNI || out.TLS.ServerName != "front.invalid" {
			t.Fatal("sing-box lost the TCP endpoint or TLS identity after IP pinning")
		}
		if (out.TLS.Reality != nil && out.TLS.Reality.Enabled) != tc.reality {
			t.Fatal("sing-box changed the TCP security mode")
		}
	}
}

// Read Xray's parsed stream settings without creating a core or a socket.
func TestAndroidXHTTPParsedIdentity(t *testing.T) {
	for _, query := range []string{
		"security=tls&sni=&serverName=front.invalid",
		"security=reality&SNI=front.invalid&pbk=AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA&sid=abcd",
	} {
		body, err := json.Marshal(request{
			URI:      "vless://00000000-0000-4000-8000-000000000001@origin.invalid:443?type=xhttp&host=cdn.invalid&" + query,
			Settings: profile.ConnectionSettings{Mode: "tun", MTU: 1400},
		})
		if err != nil {
			t.Fatal(err)
		}
		if endpoint(body) != "origin.invalid" {
			t.Fatal("the TLS identity replaced the physical endpoint")
		}
		r, err := parseRequest(body)
		if err != nil {
			t.Fatal(err)
		}
		p, err := profile.ParseXHTTP(r.URI)
		if err != nil {
			t.Fatal(err)
		}
		cfg, _, err := p.AndroidConfig(netip.MustParseAddr("2001:db8::1"), 18080)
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
		sender, err := parsed.Outbound[0].SenderSettings.GetInstance()
		if err != nil {
			t.Fatal(err)
		}
		stream := sender.(*proxyman.SenderConfig).StreamSettings
		transport, err := stream.GetEffectiveTransportSettings()
		if err != nil {
			t.Fatal(err)
		}
		if host, ok := transport.(interface{ GetHost() string }); !ok || host.GetHost() != "cdn.invalid" {
			t.Fatal("Xray lost the independent XHTTP Host after IP pinning")
		}
		security, err := stream.GetEffectiveSecuritySettings()
		if err != nil {
			t.Fatal(err)
		}
		if name, ok := security.(interface{ GetServerName() string }); !ok || name.GetServerName() != "front.invalid" {
			t.Fatal("Xray lost the TLS identity after IP pinning")
		}
	}
}

func TestXHTTPPrepareAndClose(t *testing.T) {
	directory := t.TempDir()
	body := xhttpBody("")
	if endpoint(body) != "example.org" {
		t.Fatal("Android must resolve the remote endpoint")
	}
	for _, invalid := range []string{"", "::1", "127.0.0.1", "172.28.0.1", "fdfe:7665:6c75::1", "host.example"} {
		if _, b, err := prepareSession(body, invalid, directory); err == nil || b != nil {
			t.Fatal("invalid address accepted")
		}
	}
	if endpoint(xhttpBody("&flow=xtls-rprx-vision")) != "" {
		t.Fatal("invalid flow accepted")
	}
	cfg, b, err := prepareSession(body, "2001:db8::1", directory)
	if err != nil {
		t.Fatal(err)
	}
	defer b.close()
	if activeRoute.Load() != nil {
		t.Fatal("candidate can dial before handoff")
	}
	var c struct {
		Outbounds []struct {
			Server   string
			Port     int    `json:"server_port"`
			Bind     string `json:"inet4_bind_address"`
			Password string
		}
	}
	if err = json.Unmarshal([]byte(cfg), &c); err != nil || len(c.Outbounds) != 2 {
		t.Fatal("bad config")
	}
	out := c.Outbounds[0]
	if out.Bind != "127.0.0.1" || out.Server != out.Bind || out.Port < 1 || len(out.Password) != 64 || c.Outbounds[1].Bind != "" {
		t.Fatal("only the authenticated bridge may bind loopback")
	}
	addr := netip.AddrPortFrom(netip.MustParseAddr(out.Bind), uint16(out.Port)).String()
	conn, err := net.DialTimeout("tcp4", addr, time.Second)
	if err != nil {
		t.Fatal(err)
	}
	defer conn.Close()
	conn.SetDeadline(time.Now().Add(2 * time.Second))
	if _, err = conn.Write([]byte{5, 1, 0}); err != nil {
		t.Fatal(err)
	}
	reply := make([]byte, 2)
	if _, err = io.ReadFull(conn, reply); err == nil && (reply[0] != 5 || reply[1] != 255) {
		t.Fatal("anonymous SOCKS enabled")
	}
	// Hold a real accepted connection across disconnect. A closed listener
	// by itself says nothing about sockets previously accepted by Xray.
	pending, err := net.DialTimeout("tcp4", addr, time.Second)
	if err != nil {
		t.Fatal(err)
	}
	defer pending.Close()
	if err = pending.SetDeadline(time.Now().Add(4 * time.Second)); err != nil {
		t.Fatal(err)
	}
	if _, err = pending.Write([]byte{5, 1, 2}); err != nil {
		t.Fatal(err)
	}
	if _, err = io.ReadFull(pending, reply); err != nil || reply[0] != 5 || reply[1] != 2 {
		t.Fatal("password method was not selected", err)
	}
	b.activate(func(int32) bool { return false })
	_, candidate, err := prepareSession(body, "192.0.2.1", directory)
	if err != nil {
		t.Fatal(err)
	}
	candidate.close()
	if activeRoute.Load() != &b.route {
		t.Fatal("candidate revoked active route")
	}
	b.close()
	b.close()
	if n, err := pending.Read(reply); n != 0 || err == nil || errors.Is(err, os.ErrDeadlineExceeded) {
		t.Fatal("accepted SOCKS connection outlived session", err)
	}
	if activeRoute.Load() != nil {
		t.Fatal("disconnected route still authorized")
	}
	if c, err := net.DialTimeout("tcp4", addr, time.Second); err == nil {
		c.Close()
		t.Fatal("bridge listener leaked")
	}
}

func TestGeoRequiredBeforeTransportPreparation(t *testing.T) {
	for name, uri := range map[string]string{
		"native": "socks5://example.org:1080",
		"xhttp":  "vless://00000000-0000-4000-8000-000000000001@example.org:443?security=tls&type=xhttp&path=%2Fa",
	} {
		t.Run(name, func(t *testing.T) {
			body, err := json.Marshal(request{URI: uri, Settings: profile.ConnectionSettings{
				Mode: "tun", RouteMode: "rules", Rules: []profile.RouteRule{{Type: "geosite", Value: "telegram", Action: "direct"}},
			}})
			if err != nil {
				t.Fatal(err)
			}
			if _, err = parseRequest(body); err != nil {
				t.Fatal(err)
			}
			dir := t.TempDir()
			cfg, b, err := prepareSession(body, "192.0.2.1", dir)
			if b != nil {
				b.close()
			}
			if err == nil || cfg != "" || b != nil {
				t.Fatal("prepared a session without the required dataset")
			}
			if _, err := os.Stat(filepath.Join(dir, "geo")); err != nil {
				t.Fatal("wrong Android cache location", err)
			}
		})
	}
}
