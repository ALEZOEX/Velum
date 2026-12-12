package main

import (
	"velum/daemon/profile"

	"context"
	"encoding/json"
	"errors"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"net/netip"
	"net/url"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"testing"
	"time"
)

const xhttpTestURI = "vless://00000000-0000-4000-8000-000000000001@192.0.2.1:8545?security=reality&type=xhttp&sni=example.com&pbk=AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA&sid=abcd&path=%2Fxhttp%2Fpath&host=cdn.example.com&mode=stream-up"

func TestXrayProfilePreservesXHTTP(t *testing.T) {
	cfg, e := xrayConfig(xhttpTestURI, "127.0.0.1:12345", "test-password", "")
	if e != nil {
		t.Fatal(e)
	}
	out := cfg["outbounds"].([]any)[0].(map[string]any)
	stream := out["streamSettings"].(map[string]any)
	xhttp := stream["xhttpSettings"].(map[string]any)
	if stream["network"] != "xhttp" || xhttp["path"] != "/xhttp/path" || xhttp["host"] != "cdn.example.com" || xhttp["mode"] != "stream-up" {
		t.Fatal("transport parameters changed")
	}
	peer := out["settings"].(map[string]any)["vnext"].([]any)[0].(map[string]any)
	if peer["port"] != 8545 {
		t.Fatal("server port changed")
	}
	reality := stream["realitySettings"].(map[string]any)
	if reality["serverName"] != "example.com" || reality["shortId"] != "abcd" {
		t.Fatal("Reality parameters changed")
	}
	for _, raw := range []string{strings.Replace(xhttpTestURI, "mode=stream-up", "mode=unsupported", 1), xhttpTestURI + "&flow=xtls-rprx-vision", xhttpTestURI + "&insecure=1", strings.Replace(xhttpTestURI, "sid=abcd", "sid=xyz", 1)} {
		if _, e = xrayConfig(raw, "127.0.0.1:12345", "test-password", ""); e == nil {
			t.Fatal("invalid XHTTP accepted")
		}
	}
	xray, _ := filepath.Abs("../bin/xray")
	if _, e = os.Stat(xray); e != nil {
		t.Skip("build Xray for real configuration validation")
	}
	if e = writeCheckedXray(xray, filepath.Join(t.TempDir(), "xray.json"), cfg); e != nil {
		t.Fatal(e)
	}
}

func testCorePaths(t *testing.T) (string, string) {
	t.Helper()
	core, _ := filepath.Abs("../bin/sing-box")
	xray, _ := filepath.Abs("../bin/xray")
	for _, p := range []string{core, xray} {
		if _, e := os.Stat(p); e != nil {
			t.Skip("build both pinned cores for XHTTP integration")
		}
	}
	return core, xray
}
func TestXrayBridgeHTTPAndCrashCleanup(t *testing.T) {
	core, xray := testCorePaths(t)
	origin := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		_, _ = w.Write([]byte("actual-xhttp-response"))
	}))
	defer origin.Close()
	address, e := freeAddress()
	if e != nil {
		t.Fatal(e)
	}
	_, port, _ := net.SplitHostPort(address)
	number, _ := strconv.Atoi(port)
	cfg := map[string]any{"log": map[string]any{"loglevel": "warning"}, "inbounds": []any{map[string]any{"listen": "127.0.0.1", "port": number, "protocol": "vless", "settings": map[string]any{"clients": []any{map[string]any{"id": "00000000-0000-4000-8000-000000000001"}}, "decryption": "none"}, "streamSettings": map[string]any{"network": "xhttp", "security": "none", "xhttpSettings": map[string]any{"path": "/test-xhttp", "mode": "auto"}}}}, "outbounds": []any{map[string]any{"protocol": "freedom", "settings": map[string]any{"finalRules": []any{map[string]any{"action": "allow", "network": "tcp", "ip": []string{"127.0.0.1/32"}, "port": strings.Split(origin.URL, ":")[2]}}}}}}
	configPath := filepath.Join(t.TempDir(), "server.json")
	if e = writeCheckedXray(xray, configPath, cfg); e != nil {
		t.Fatal(e)
	}
	var logs logBuffer
	server, serverDone, e := startCompanion(xray, configPath, address, &logs)
	if e != nil {
		t.Fatal(e)
	}
	defer stopProcess(server, serverDone)
	local, e := freeAddress()
	if e != nil {
		t.Fatal(e)
	}
	_, port, _ = net.SplitHostPort(local)
	proxyPort, _ := strconv.Atoi(port)
	s := &service{core: core, xray: xray, dir: t.TempDir(), state: "disconnected"}
	defer s.stop()
	raw := "vless://00000000-0000-4000-8000-000000000001@" + address + "?type=xhttp&security=none&path=%2Ftest-xhttp&mode=auto"
	if e = s.connectRequest(ConnectRequest{URI: raw, Settings: ConnectionSettings{ProxyPort: proxyPort}}); e != nil {
		t.Fatal(e)
	}
	proxy, _ := url.Parse("http://" + local)
	transport := &http.Transport{Proxy: http.ProxyURL(proxy)}
	defer transport.CloseIdleConnections()
	client := &http.Client{Transport: transport, Timeout: 10 * time.Second}
	response, e := client.Get(origin.URL)
	if e != nil {
		t.Logf("server logs: %+v; service logs: %+v", logs.entries(), s.logs.entries())
		t.Fatal(e)
	}
	body, e := io.ReadAll(response.Body)
	response.Body.Close()
	if e != nil || string(body) != "actual-xhttp-response" {
		t.Fatal("XHTTP did not forward actual HTTP")
	}
	if s.desired.URI != raw {
		t.Fatal("original profile was substituted")
	}
	primaryDone, companionDone := s.done, s.xrayDone
	if e = s.xrayCmd.Process.Kill(); e != nil {
		t.Fatal(e)
	}
	select {
	case <-companionDone:
	case <-time.After(3 * time.Second):
		t.Fatal("Xray wait did not finish")
	}
	s.inspectProcess()
	if s.state != "error" || s.cmd != nil || s.xrayCmd != nil {
		t.Fatal("companion crash left running state")
	}
	select {
	case <-primaryDone:
	default:
		t.Fatal("sing-box survived companion crash")
	}
	if _, e = os.Stat(filepath.Join(s.dir, "xray.json")); !os.IsNotExist(e) {
		t.Fatal("secret companion config remains")
	}
	// A subsequent connection must start cleanly and stop both children.
	if e = s.connectRequest(ConnectRequest{URI: raw, Settings: ConnectionSettings{ProxyPort: proxyPort}}); e != nil {
		t.Fatal(e)
	}
	primaryDone, companionDone = s.done, s.xrayDone
	s.stop()
	for _, done := range []chan struct{}{primaryDone, companionDone} {
		select {
		case <-done:
		default:
			t.Fatal("child survived stop")
		}
	}
}

func TestBridgeAuthenticationAndLoopback(t *testing.T) {
	out, e := bridgeOutbound("127.0.0.1:12345", "test-password")
	if e != nil {
		t.Fatal(e)
	}
	if out["password"] != "test-password" || out["username"] != "velum" || out["bind_interface"] == nil {
		t.Fatal("bridge is not authenticated/local")
	}
	cfg, e := profile.BuildConfigWithOutbound(out, false, "", ConnectionSettings{})
	if e != nil {
		t.Fatal(e)
	}
	checkCoreConfig(t, cfg)
	encoded, _ := json.Marshal(cfg)
	if !strings.Contains(string(encoded), "test-password") {
		t.Fatal("bridge credentials not forwarded")
	}
}

func freeAddress() (string, error) {
	l, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		return "", err
	}
	address := l.Addr().String()
	err = l.Close()
	return address, err
}

// The upstream VLESS test server has no SOCKS listener. Only this fixture
// may use plain TCP readiness. Real clients must negotiate the bridge method.
func startCompanion(executable, path, address string, logs *logBuffer) (*exec.Cmd, chan struct{}, error) {
	cmd, done, err := startXrayContext(context.Background(), executable, path, address, logs, func(net.Conn) error { return nil })
	if err != nil {
		return nil, nil, errors.Join(err, stopProcess(cmd, done))
	}
	return cmd, done, nil
}

func TestXrayReadinessRequiresPasswordMethod(t *testing.T) {
	for _, tc := range []struct {
		name  string
		reply []byte
		want  bool
	}{
		{"TCP only", nil, false},
		{"HTTP instead of SOCKS", []byte("HT"), false},
		{"anonymous SOCKS", []byte{5, 0}, false},
		{"short reply", []byte{5}, false},
		{"password method", []byte{5, 2}, true},
	} {
		t.Run(tc.name, func(t *testing.T) {
			client, server := net.Pipe()
			defer client.Close()
			defer server.Close()
			if err := client.SetDeadline(time.Now().Add(3 * time.Second)); err != nil {
				t.Fatal(err)
			}
			result := make(chan error, 1)
			go func() { result <- checkBridge(client); client.Close() }()
			var greeting [3]byte
			if _, err := io.ReadFull(server, greeting[:]); err != nil || greeting != [3]byte{5, 1, 2} {
				t.Fatalf("bad greeting: %v", err)
			}
			if len(tc.reply) > 0 {
				if _, err := server.Write(tc.reply); err != nil {
					t.Fatal(err)
				}
			}
			if len(tc.reply) < 2 {
				server.Close()
			} else if n, err := server.Read(greeting[:]); n != 0 || err != io.EOF {
				t.Fatalf("probe continued past negotiation: %d %v", n, err)
			}
			if err := <-result; (err == nil) != tc.want {
				t.Fatalf("unexpected readiness: %v", err)
			}
		})
	}
}

func TestXHTTPDesktopEndpointAndLegacyProfile(t *testing.T) {
	raw := "vless://00000000-0000-4000-8000-000000000001@origin.invalid:8443?type=splithttp&security=tls&host=cdn.invalid&alpn=h2%2Chttp%2F1.1&fp=chrome"
	endpoint, err := endpointOutbound(raw)
	if err != nil || endpoint["server"] != "origin.invalid" || endpoint["server_port"] != 8443 {
		t.Fatalf("endpoint did not preserve original authority: %v", err)
	}
	if _, err := endpointOutbound(raw + "&mode=other"); err == nil {
		t.Fatal("invalid mode passed validation before TCP probe")
	}
	// The legacy dry-run path accepted an unspecified pin without looking up the name.
	if _, err := xrayConfigPinned(raw, "127.0.0.1:12345", "validation-only", "", netip.IPv4Unspecified()); err != nil {
		t.Fatalf("desktop dry run failed: %v", err)
	}
	cfg, err := xrayConfigPinned(raw, "127.0.0.1:21408", "test-password", "eth0", netip.MustParseAddr("192.0.2.8"))
	if err != nil {
		t.Fatal(err)
	}
	out := cfg["outbounds"].([]any)[0].(map[string]any)
	stream := out["streamSettings"].(map[string]any)
	tls := stream["tlsSettings"].(map[string]any)
	settings := stream["xhttpSettings"].(map[string]any)
	if stream["sockopt"].(map[string]any)["interface"] != "eth0" || stream["network"] != "xhttp" ||
		tls["serverName"] != "origin.invalid" || tls["fingerprint"] != "chrome" ||
		strings.Join(tls["alpn"].([]string), ",") != "h2,http/1.1" || settings["host"] != "cdn.invalid" ||
		settings["mode"] != "auto" || settings["path"] != "/" || cfg["log"].(map[string]any)["loglevel"] != "warning" {
		t.Fatal("desktop transport or interface changed")
	}
}
