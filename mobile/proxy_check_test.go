//go:build velum_overlay && with_gvisor && with_wireguard

package main

import (
	"bufio"
	"context"
	"crypto/tls"
	"crypto/x509"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log"
	"net"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"github.com/sagernet/sing-vmess/vless"
	"velum/daemon/profile"
	"velum/daemon/wireguardprofile"
)

func proxyTestPlatform(protect func(int32) bool) *androidPlatform {
	return &androidPlatform{fd: -1, name: "test0", index: 42, mtu: 1500, protect: protect}
}

func proxyTestRequest(uri string) []byte {
	body, _ := json.Marshal(request{URI: uri, Settings: profile.ConnectionSettings{Mode: "tun"}})
	return body
}

func proxyTestSession(t *testing.T, p *androidPlatform, outbound string) *session {
	t.Helper()
	// The default is deliberately direct. A valid probe bypasses that
	// default, passes an FQDN to the proxy and protects the proxy socket.
	cfg := `{"log":{"disabled":true},"route":{"auto_detect_interface":true,"final":"direct"},"outbounds":[{"type":"direct","tag":"direct"},` + outbound + `]}`
	s, err := newProxySession(cfg, p, nil)
	if err != nil {
		t.Fatal(err)
	}
	if err := s.box.Start(); err != nil {
		closeSession(&s)
		t.Fatal(err)
	}
	return s
}

func TestProxyCheckThroughSelectedOutbound(t *testing.T) {
	dir := t.TempDir()
	if err := setupPlatform(dir); err != nil {
		t.Fatal(err)
	}
	var dns, connects, requests, protected atomic.Int32
	resolver := net.DefaultResolver
	net.DefaultResolver = &net.Resolver{PreferGo: true, Dial: func(context.Context, string, string) (net.Conn, error) {
		dns.Add(1)
		return nil, errors.New("test resolver disabled")
	}}
	defer func() { net.DefaultResolver = resolver }()
	t.Setenv("HTTPS_PROXY", "http://127.0.0.1:1")

	var code atomic.Int32
	code.Store(200)
	origin := httptest.NewUnstartedServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		requests.Add(1)
		if r.TLS == nil || r.TLS.ServerName != "example.com" || r.Method != "HEAD" ||
			r.Host != "example.com" || r.RequestURI != "/" || r.Header.Get("Authorization") != "" ||
			r.Header.Get("Proxy-Authorization") != "" || r.Header.Get("Cookie") != "" {
			t.Error("unexpected HTTPS request or credentials at target")
		}
		status := int(code.Load())
		switch status {
		case 302:
			w.Header().Set("Location", "https://redirect.invalid/")
		case 201:
			w.Header().Set("X-Too-Large", strings.Repeat("X", 17<<10))
		}
		w.WriteHeader(status)
	}))
	origin.Config.ErrorLog = log.New(io.Discard, "", 0)
	origin.StartTLS()
	defer origin.Close()
	roots := x509.NewCertPool()
	roots.AddCert(origin.Certificate())

	// This fixture can only connect to our loopback origin. It has no
	// DNS or generic forwarding path, even if a test sends a bad target.
	proxy := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		connects.Add(1)
		if r.Method != "CONNECT" || r.Host != "example.com:443" || r.Header.Get("Proxy-Authorization") == "" {
			t.Error("proxy did not receive authenticated domain CONNECT")
			w.WriteHeader(403)
			return
		}
		up, err := net.DialTimeout("tcp", origin.Listener.Addr().String(), 2*time.Second)
		if err != nil {
			t.Error(err)
			return
		}
		defer up.Close()
		down, _, err := w.(http.Hijacker).Hijack()
		if err != nil {
			t.Error(err)
			return
		}
		defer down.Close()
		_, _ = io.WriteString(down, "HTTP/1.1 200 OK\r\n\r\n")
		go func() { _, _ = io.Copy(up, down); _ = up.Close() }()
		_, _ = io.Copy(down, up)
	}))
	defer proxy.Close()

	port := proxy.Listener.Addr().(*net.TCPAddr).Port
	protect := func(fd int32) bool { protected.Add(1); return fd >= 0 }
	ctx := t.Context()
	p := proxyTestPlatform(protect)
	body := proxyTestRequest(fmt.Sprintf("http://user:fixture@origin.invalid:%d", port))
	if ms := measureCandidateProxy(ctx, body, "127.0.0.1", dir, p, roots); ms < 1 || !p.closed.Load() {
		t.Fatalf("prospective check failed or leaked session: %d", ms)
	}
	s := proxyTestSession(t, proxyTestPlatform(protect), fmt.Sprintf(`{"tag":"proxy","type":"http","server":"127.0.0.1","server_port":%d,"username":"user","password":"fixture"}`, port))
	defer closeSession(&s)
	if ms := s.checkProxy(ctx); ms != 0 {
		t.Fatal("production trust accepted a test certificate")
	}
	for _, status := range []int32{200, 204, 302, 401, 503, 201} {
		code.Store(status)
		if ok := s.measureProxy(ctx, roots) > 0; ok != (status == 200 || status == 204) {
			t.Errorf("unexpected probe result for fixture status %d", status)
		}
	}
	if dns.Load() != 0 || requests.Load() != 7 || connects.Load() != 8 || protected.Load() != 8 {
		t.Fatalf("DNS=%d HTTP requests=%d CONNECT=%d protected=%d", dns.Load(), requests.Load(), connects.Load(), protected.Load())
	}
}

func TestProxyCheckStalledHandshake(t *testing.T) {
	if err := setupPlatform(t.TempDir()); err != nil {
		t.Fatal(err)
	}
	for _, protocol := range []string{"socks", "http", "ws", "httpupgrade", "grpc", "h2", "tls"} {
		t.Run(protocol, func(t *testing.T) {
			listener, err := net.Listen("tcp4", "127.0.0.1:0")
			if err != nil {
				t.Fatal(err)
			}
			defer listener.Close()
			_ = listener.(*net.TCPListener).SetDeadline(time.Now().Add(4 * time.Second))
			var calls atomic.Int32
			p := proxyTestPlatform(func(int32) bool { calls.Add(1); return true })
			outbound := map[string]any{"type": protocol, "tag": "proxy", "server": "127.0.0.1", "server_port": listener.Addr().(*net.TCPAddr).Port}
			if protocol != "socks" && protocol != "http" {
				outbound["type"] = "vless"
				outbound["uuid"] = "00000000-0000-4000-8000-000000000001"
				if protocol == "tls" || protocol == "h2" {
					outbound["tls"] = map[string]any{"enabled": true, "server_name": "test.invalid"}
				}
				if protocol == "h2" {
					outbound["transport"] = map[string]string{"type": "http"}
				} else if protocol != "tls" {
					outbound["transport"] = map[string]string{"type": protocol}
				}
			}
			cfg, _ := json.Marshal(outbound)
			s := proxyTestSession(t, p, string(cfg))
			defer closeSession(&s)
			captured := s
			ctx, cancel := context.WithCancel(t.Context())
			defer cancel()
			result := make(chan int, 1)
			go func() { result <- captured.checkProxy(ctx) }()
			conn, err := listener.Accept()
			if err != nil {
				t.Fatal(err)
			}
			defer conn.Close()
			_ = conn.SetDeadline(time.Now().Add(2 * time.Second))
			if _, err := io.ReadFull(conn, make([]byte, 1)); err != nil {
				t.Fatal("no proxy handshake")
			}
			if protocol == "http" || protocol == "h2" || protocol == "tls" {
				cancel()
			} else {
				closeSession(&s)
			}
			if _, err := io.Copy(io.Discard, conn); err != nil {
				t.Fatal("cancelled handshake left the physical socket open", err)
			}
			select {
			case ms := <-result:
				if ms != 0 {
					t.Fatal("cancelled check succeeded")
				}
			case <-time.After(2 * time.Second):
				t.Fatal("cancelled probe still running")
			}
			closeSession(&s)
			if captured.checkProxy(t.Context()) != 0 || p.protectSocket(12) || calls.Load() != 1 {
				t.Fatal("stale session still authorized socket callbacks")
			}
		})
	}
}

func TestProxyCheckFailsClosed(t *testing.T) {
	dir := t.TempDir()
	if err := setupPlatform(dir); err != nil {
		t.Fatal(err)
	}
	var calls atomic.Int32
	reject := func(int32) bool { calls.Add(1); return false }
	ctx := t.Context()
	for _, outbound := range []string{`{"tag":"proxy","type":"direct"}`, `{"tag":"other","type":"direct"}`} {
		s := proxyTestSession(t, proxyTestPlatform(reject), outbound)
		ms := s.checkProxy(ctx)
		closeSession(&s)
		if ms > 0 || calls.Load() != 0 {
			t.Fatal("direct fallback attempted")
		}
	}
	check := func(body []byte) int {
		return checkCandidateProxy(ctx, body, "127.0.0.1", dir, proxyTestPlatform(reject))
	}
	if check(proxyTestRequest(wireguardprofile.Scheme+"127.0.0.1:51820/fixture")) != -1 {
		t.Fatal("unsupported WireGuard did not return a distinct status")
	}
	if check(proxyTestRequest("http://192.0.2.1:443")) != 0 || calls.Load() != 0 {
		t.Fatal("mismatched pin reached callback")
	}
	if check(proxyTestRequest("http://proxy.invalid:443")) != 0 || calls.Load() == 0 {
		t.Fatal("failed Android socket protection did not stop the check")
	}
	route := &xhttpRoute{}
	activeRoute.Store(route)
	defer activeRoute.Store(nil)
	if check(xhttpBody("")) != 0 || activeRoute.Load() != route {
		t.Fatal("prospective check replaced active XHTTP")
	}
}

func TestProxyCheckVLESS(t *testing.T) {
	dir := t.TempDir()
	if err := setupPlatform(dir); err != nil {
		t.Fatal(err)
	}
	// Use Go's synthetic example.com certificate. The VLESS test peer
	// itself terminates the inner TLS session, never forwarding traffic.
	origin := httptest.NewTLSServer(http.NotFoundHandler())
	defer origin.Close()
	roots := x509.NewCertPool()
	roots.AddCert(origin.Certificate())
	listener, err := net.ListenTCP("tcp4", &net.TCPAddr{IP: net.IPv4(127, 0, 0, 1)})
	if err != nil {
		t.Fatal(err)
	}
	defer listener.Close()
	_ = listener.SetDeadline(time.Now().Add(4 * time.Second))
	body := proxyTestRequest(fmt.Sprintf("vless://00000000-0000-4000-8000-000000000001@edge.invalid:%d?type=tcp", listener.Addr().(*net.TCPAddr).Port))
	p := proxyTestPlatform(func(int32) bool { return true })
	result := make(chan int, 1)
	go func() { result <- measureCandidateProxy(t.Context(), body, "127.0.0.1", dir, p, roots) }()
	conn, err := listener.Accept()
	if err != nil {
		t.Fatal(err)
	}
	defer conn.Close()
	_ = conn.SetDeadline(time.Now().Add(3 * time.Second))
	v, err := vless.ReadRequest(conn)
	if err != nil || v.Destination.Fqdn != "example.com" || v.Destination.Port != 443 {
		t.Fatal("proxy did not receive a VLESS request for the domain")
	}
	if _, err := conn.Write([]byte{vless.Version, 0}); err != nil {
		t.Fatal(err)
	}
	server := tls.Server(conn, origin.TLS)
	request, err := http.ReadRequest(bufio.NewReader(server))
	if err != nil || request.Method != "HEAD" || request.Host != "example.com" {
		t.Fatal("missing HTTPS request after VLESS negotiation", err)
	}
	if _, err := io.WriteString(server, "HTTP/1.1 200 OK\r\n\r\n"); err != nil {
		t.Fatal(err)
	}
	if ms := <-result; ms <= 0 || !p.closed.Load() {
		t.Fatal("VLESS probe failed or its service was not closed")
	}
}

func TestProxyCheckHysteria2Cancel(t *testing.T) {
	dir := t.TempDir()
	if err := setupPlatform(dir); err != nil {
		t.Fatal(err)
	}
	socket, err := net.ListenPacket("udp4", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer socket.Close()
	var calls atomic.Int32
	p := proxyTestPlatform(func(int32) bool { calls.Add(1); return true })
	body := proxyTestRequest(fmt.Sprintf("hy2://fixture@edge.invalid:%d", socket.LocalAddr().(*net.UDPAddr).Port))
	ctx, cancel := context.WithCancel(t.Context())
	defer cancel()
	result := make(chan int, 1)
	go func() { result <- checkCandidateProxy(ctx, body, "127.0.0.1", dir, p) }()
	_ = socket.SetReadDeadline(time.Now().Add(4 * time.Second))
	if _, _, err = socket.ReadFrom(make([]byte, 1500)); err != nil {
		t.Fatal(err)
	}
	cancel()
	select {
	case ms := <-result:
		if ms != 0 || !p.closed.Load() || calls.Load() != 1 {
			t.Fatal("unexpected QUIC check")
		}
	case <-time.After(2 * time.Second):
		t.Fatal("cancelled QUIC check still running")
	}
}
