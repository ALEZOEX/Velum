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
	type stream struct {
		peer string
		done <-chan struct{}
	}
	started := make(chan stream, 3)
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
		started <- stream{r.RemoteAddr, r.Context().Done()}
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

	// Keep two real concurrent streams open. The server reports the exact
	// physical peer and a done channel for each request after its first byte.
	type probe struct {
		cancel context.CancelFunc
		result <-chan int
		remote stream
	}
	start := func() probe {
		t.Helper()
		ctx, cancel := context.WithTimeout(t.Context(), 4*time.Second)
		t.Cleanup(cancel)
		result := make(chan int, 1)
		go func() { result <- check(ctx) }()
		select {
		case peer := <-started:
			return probe{cancel, result, peer}
		case <-ctx.Done():
			t.Fatal("no HTTP/2 stream")
		case <-result:
			t.Fatal("probe exited without sending data")
		}
		return probe{}
	}
	stopped := func(p probe) {
		t.Helper()
		deadline := time.After(2 * time.Second)
		select {
		case ms := <-p.result:
			if ms != 0 {
				t.Fatal("cancelled check succeeded")
			}
		case <-deadline:
			t.Fatal("check did not stop")
		}
		select {
		case <-p.remote.done:
		case <-deadline:
			t.Fatal("physical peer still sees a cancelled stream")
		}
	}

	first := start()
	parallel := start()
	first.cancel()
	stopped(first)
	// A third successful stream on the same connection is a barrier. A
	// single-stream cancellation must leave the other request pending.
	reused := start()
	if first.remote.peer != parallel.remote.peer || first.remote.peer != reused.remote.peer {
		t.Fatal("checks did not share one HTTP/2 socket")
	}
	select {
	case <-parallel.remote.done:
		t.Fatal("cancellation reset a concurrent stream")
	case <-parallel.result:
		t.Fatal("concurrent check stopped before shutdown")
	default:
	}
	closeSession(&s)
	stopped(parallel)
	stopped(reused)
}
