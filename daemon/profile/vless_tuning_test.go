package profile_test

import (
	"bytes"
	"context"
	"encoding/json"
	"net/netip"
	"os"
	"os/exec"
	"path/filepath"
	"reflect"
	"strings"
	"testing"
	"time"

	"velum/daemon/profile"
)

const (
	vlessTuning = "packetEncoding=xudp&tcpKeepAliveIdle=30&tcpKeepAliveInterval=15"
	grpcTuning  = "grpcIdleTimeout=300&grpcHealthCheckTimeout=20&grpcPermitWithoutStream=true&grpcInitialWindowsSize=35538"
	xhttpTuning = vlessTuning + "&xPaddingBytes=100-1000&xmuxHKeepAlivePeriod=25&xmuxHMaxReusableSecs=3600-7200&xmuxMaxConnections=4"
)

func TestVLESSTuningNative(t *testing.T) {
	for _, transport := range []string{"", "type=tcp&", "type=grpc&serviceName=my%2Bservice&"} {
		raw := tlsLink + "sni=front.invalid&" + transport
		want, err := profile.Outbound(raw)
		if err != nil {
			t.Fatal(err)
		}
		// 1.12.12 cannot set outbound keepalives. Sending inbound-only
		// fields to it would make the entire configuration invalid.
		want["packet_encoding"] = "xudp"
		got, err := profile.Outbound(raw + vlessTuning)
		if err != nil || !reflect.DeepEqual(got, want) {
			t.Fatalf("unexpected native VLESS options for %q: %v", transport, err)
		}
		if strings.Contains(transport, "grpc") {
			if got["tls"].(map[string]any)["server_name"] != "front.invalid" ||
				got["transport"].(map[string]any)["service_name"] != "my+service" {
				t.Fatal("gRPC lost its TLS host or service name")
			}
		}
	}
}

func TestVLESSTuningGRPC(t *testing.T) {
	const base = tlsLink + "type=grpc&sni=front.invalid&serviceName=my%2Bservice&"
	out, err := profile.Outbound(base + vlessTuning + "&" + grpcTuning)
	if err != nil {
		t.Fatal(err)
	}
	want := map[string]any{
		"type": "grpc", "service_name": "my+service",
		"idle_timeout": "300s", "ping_timeout": "20s", "permit_without_stream": true,
	}
	if !reflect.DeepEqual(out["transport"], want) || out["packet_encoding"] != "xudp" ||
		out["tls"].(map[string]any)["server_name"] != "front.invalid" {
		t.Fatal("gRPC lost its TLS host, service name or keepalive options")
	}
	out, err = profile.Outbound(base + "grpcPermitWithoutStream=false")
	if err != nil || out["transport"].(map[string]any)["permit_without_stream"] != false {
		t.Fatalf("explicit false lost: %v", err)
	}
	for _, query := range []string{
		"grpcIdleTimeout=1", "grpcHealthCheckTimeout=3600", "grpcPermitWithoutStream=true", "grpcInitialWindowsSize=16777216",
	} {
		if _, err := profile.Outbound(base + query); err != nil {
			t.Errorf("rejected %s: %v", query, err)
		}
		if _, err := profile.ParseXHTTP(link + "&" + query); err == nil {
			t.Errorf("accepted gRPC setting on XHTTP: %s", query)
		}
		for _, raw := range []string{
			tlsLink + query, base + query + "&" + query,
			strings.Replace(base, "vless", "trojan", 1) + query,
		} {
			if _, err := profile.Outbound(raw); err == nil {
				t.Errorf("accepted misplaced or repeated %s", query)
			}
		}
	}
	for _, query := range []string{
		"grpcIdleTimeout=3601", "grpcIdleTimeout=030", "grpcHealthCheckTimeout=0", "grpcHealthCheckTimeout=1s",
		"grpcPermitWithoutStream=1", "grpcPermitWithoutStream=False", "grpcPermitWithoutStream=",
		"grpcInitialWindowsSize=0", "grpcInitialWindowsSize=16777217", "grpcInitialWindowsSize=1.5",
		"idle_timeout=300", "grpcSettings=%7B%7D", "authority=private",
	} {
		if _, err := profile.Outbound(base + query); err == nil || strings.Contains(err.Error(), "private") {
			t.Errorf("expected a redacted error for %q, got %v", query, err)
		}
	}
}

func TestVLESSTuningXHTTP(t *testing.T) {
	for _, kind := range []string{"xhttp", "splithttp"} {
		p, err := profile.ParseXHTTP(strings.Replace(link, "xhttp", kind, 1) + "&" + realityOptions + "&" + xhttpTuning)
		if err != nil {
			t.Fatal(err)
		}
		ip := netip.MustParseAddr("192.0.2.1")
		android, _, err := p.AndroidConfig(ip, 18080)
		if err != nil {
			t.Fatal(err)
		}
		desktop, err := p.DesktopConfig(ip, 18080, "fixture", "eth0")
		if err != nil {
			t.Fatal(err)
		}
		for platform, cfg := range map[string]map[string]any{"android": android, "desktop": desktop} {
			outbound := cfg["outbounds"].([]any)[0].(map[string]any)
			stream := outbound["streamSettings"].(map[string]any)
			wantSock := map[string]any{"tcpKeepAliveIdle": 30, "tcpKeepAliveInterval": 15}
			if platform == "desktop" {
				wantSock["interface"] = "eth0"
			}
			wantXHTTP := map[string]any{
				"mode": "auto", "path": "/", "host": "", "xPaddingBytes": "100-1000",
				"xmux": map[string]any{"hKeepAlivePeriod": 25, "hMaxReusableSecs": "3600-7200", "maxConnections": 4},
			}
			if !reflect.DeepEqual(stream["sockopt"], wantSock) || !reflect.DeepEqual(stream["xhttpSettings"], wantXHTTP) {
				t.Fatalf("%s %s did not preserve typed settings and interface binding", platform, kind)
			}
			data, err := json.Marshal(outbound)
			if err != nil || strings.Contains(string(data), "packetEncoding") {
				t.Fatal("Xray VLESS has no explicit packetEncoding field")
			}
		}
	}
}

func TestVLESSTuningValidation(t *testing.T) {
	for _, query := range []string{
		"tcpKeepAliveIdle=1", "tcpKeepAliveInterval=3600", "xPaddingBytes=1-4096",
		"xmuxHMaxReusableSecs=1-86400", "xmuxHKeepAlivePeriod=3600", "xmuxMaxConnections=16",
		"xPaddingBytes=100-100", "packetEncoding=xudp",
	} {
		if _, err := profile.ParseXHTTP(link + "&" + query); err != nil {
			t.Errorf("rejected %s: %v", query, err)
		}
		if _, err := profile.ParseXHTTP(link + "&" + query + "&" + query); err == nil {
			t.Errorf("accepted repeated %s", query)
		}
	}
	for _, query := range []string{
		"packetEncoding=", "packetEncoding=packetaddr", "packetEncoding=XUDP", "packetEncoding=private",
		"tcpKeepAliveIdle=0", "tcpKeepAliveIdle=3601", "tcpKeepAliveInterval=-1", "tcpKeepAliveInterval=030",
		"tcpKeepAliveInterval=%2B15", "xmuxMaxConnections=1.5", "xmuxMaxConnections=17", "xmuxHKeepAlivePeriod=3601",
		"xmuxHKeepAlivePeriod=9999999999999999999999", "xmuxHKeepAlivePeriod=0", "xmuxMaxConnections=",
		"xPaddingBytes=0-8", "xPaddingBytes=8-7", "xPaddingBytes=2-4097", "xPaddingBytes=1-2-3",
		"xPaddingBytes=100", "xPaddingBytes=01-20", "xPaddingBytes=1-20%0A", "xmuxHMaxReusableSecs=1-86401",
		"xmuxHMaxReusableSecs=1-", "xmuxHMaxReusableSecs=-1-1", "xmuxHMaxReusableSecs=3-2",
		"extra=%7B%7D", "sockopt=%7B%7D", "xmux=%7B%7D", "insecure=1", "allowInsecure=true",
		"tcpKeepAliveIdle=30&tcpKeepAlive%49dle=30", "packet_encoding=xudp",
	} {
		if _, err := profile.ParseXHTTP(link + "&" + query); err == nil || strings.Contains(err.Error(), "private") {
			t.Errorf("expected a redacted error for %q, got %v", query, err)
		}
	}
	for _, raw := range []string{
		tlsLink + "type=tcp&xPaddingBytes=1-2", tlsLink + "type=grpc&xmuxMaxConnections=4",
		tlsLink + "xmuxHKeepAlivePeriod=25", tlsLink + "type=ws&tcpKeepAliveIdle=30",
		tlsLink + "type=http&tcpKeepAliveInterval=15", tlsLink + "packetEncoding=xudp&packetEncoding=xudp",
		strings.Replace(tlsLink, "vless", "vmess", 1) + "packetEncoding=xudp",
		strings.Replace(tlsLink, "vless", "trojan", 1) + "tcpKeepAliveIdle=30",
	} {
		if _, err := profile.Outbound(raw); err == nil {
			t.Errorf("accepted misplaced or repeated native option: %s", raw)
		}
	}
}

// Opt-in checks use only synthetic endpoints and never start a client.
func TestVLESSTuningCoreCheck(t *testing.T) {
	check := func(t *testing.T, env string, cfg map[string]any, args ...string) {
		t.Helper()
		core := os.Getenv(env)
		if core == "" {
			t.Skip("set " + env + " to a trusted pinned core")
		}
		if !filepath.IsAbs(core) {
			t.Fatal("expected an absolute binary path")
		}
		b, err := json.Marshal(cfg)
		if err != nil {
			t.Fatal(err)
		}
		ctx, cancel := context.WithTimeout(t.Context(), 20*time.Second)
		defer cancel()
		cmd := exec.CommandContext(ctx, core, args...)
		cmd.Dir = t.TempDir()
		cmd.Stdin = bytes.NewReader(b)
		if output, err := cmd.CombinedOutput(); err != nil {
			t.Fatalf("configuration check failed: %v %s", err, output)
		}
	}
	t.Run("xray", func(t *testing.T) {
		p, err := profile.ParseXHTTP(link + "&" + realityOptions + "&" + xhttpTuning)
		if err != nil {
			t.Fatal(err)
		}
		ip := netip.MustParseAddr("192.0.2.1")
		desktop, err := p.DesktopConfig(ip, 18080, "fixture", "lo")
		if err != nil {
			t.Fatal(err)
		}
		android, _, err := p.AndroidConfig(ip, 18080)
		if err != nil {
			t.Fatal(err)
		}
		for _, cfg := range []map[string]any{desktop, android} {
			check(t, "VELUM_TEST_XRAY", cfg, "run", "-test", "-config", "stdin:")
		}
	})
	for _, transport := range []string{"tcp", "grpc"} {
		t.Run(transport, func(t *testing.T) {
			raw := "vless://00000000-0000-4000-8000-000000000001@192.0.2.1:443?type=" + transport + "&" + realityOptions + "&" + vlessTuning
			if transport == "grpc" {
				raw += "&serviceName=fixture&" + grpcTuning
			}
			cfg, err := profile.Config(raw, false, "")
			if err != nil {
				t.Fatal(err)
			}
			check(t, "VELUM_TEST_CORE", cfg, "check", "-c", "stdin")
		})
	}
}
