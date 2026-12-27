//go:build velum_overlay && with_gvisor && with_wireguard

package main

import (
	"context"
	"encoding/pem"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"sync/atomic"
	"testing"
	"time"
)

func TestProxyCheckXHTTPDeniedSocket(t *testing.T) {
	dir := t.TempDir()
	if err := setupPlatform(dir); err != nil {
		t.Fatal(err)
	}
	ctx, cancel := context.WithCancel(t.Context())
	defer cancel()
	var denied atomic.Bool
	p := proxyTestPlatform(func(int32) bool {
		if route := activeRoute.Load(); route != nil && route.endpoint.String() == "192.0.2.1:443" {
			denied.Store(true)
		}
		cancel()
		return false
	})
	if ms := checkCandidateProxy(ctx, xhttpBody(""), "192.0.2.1", dir, p); ms != 0 || !denied.Load() || !p.closed.Load() || activeRoute.Load() != nil {
		t.Fatalf("XHTTP result=%d denied=%v closed=%v", ms, denied.Load(), p.closed.Load())
	}
}

func TestProxyCheckSharedHTTP2(t *testing.T) {
	for _, transport := range []string{"http", "grpc"} {
		t.Run(transport, func(t *testing.T) { checkSharedHTTP2(t, transport) })
	}
}

func checkSharedHTTP2(t *testing.T, transport string) {
	if err := setupPlatform(t.TempDir()); err != nil {
		t.Fatal(err)
	}
	started := make(chan string, 2)
	server := httptest.NewUnstartedServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.ProtoMajor != 2 {
			t.Error("expected HTTP/2")
			return
		}
		if _, err := io.ReadFull(r.Body, make([]byte, 1)); err != nil {
			return
		}
		if transport == "grpc" {
			w.WriteHeader(http.StatusOK)
			w.(http.Flusher).Flush()
		}
		started <- r.RemoteAddr
		<-r.Context().Done()
	}))
	server.EnableHTTP2 = true
	server.StartTLS()
	defer server.Close()
	cert := pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: server.Certificate().Raw})
	outbound := fmt.Sprintf(`{
        "tag":"proxy","type":"vless","uuid":"00000000-0000-4000-8000-000000000001",
        "server":"127.0.0.1","server_port":%d,
        "tls":{"enabled":true,"server_name":"example.com","certificate":%q},
        "transport":{"type":%q}
    }`, server.Listener.Addr().(*net.TCPAddr).Port, cert, transport)
	s := proxyTestSession(t, proxyTestPlatform(func(int32) bool { return true }), outbound)
	defer closeSession(&s)
	check := s.checkProxy
	var first string
	// Cancel one stream, reuse its underlying connection, then shut
	// down the entire session with the next stream still pending.
	for i := range 2 {
		ctx, cancel := context.WithTimeout(t.Context(), 4*time.Second)
		result := make(chan int, 1)
		go func() { result <- check(ctx) }()
		select {
		case peer := <-started:
			if first != "" && first != peer {
				cancel()
				t.Fatal("check closed the shared HTTP/2 socket")
			}
			first = peer
		case <-ctx.Done():
			cancel()
			t.Fatal("no HTTP/2 stream")
		case <-result:
			cancel()
			t.Fatal("probe exited without sending data")
		}
		if i == 0 {
			cancel()
		} else {
			closeSession(&s)
			cancel()
		}
		select {
		case ms := <-result:
			if ms != 0 {
				t.Fatal("cancelled check succeeded")
			}
		case <-time.After(2 * time.Second):
			t.Fatal("check did not stop")
		}
	}
}
