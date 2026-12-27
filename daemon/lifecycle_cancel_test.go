//go:build linux

package main

import (
	"context"
	"errors"
	"net/http"
	"net/http/httptest"
	"os/exec"
	"strings"
	"sync"
	"testing"
)

// A regression must fail the test without leaving it blocked behind the barrier.
func requestDuringF11Stop(t *testing.T, s *service, path string, body any) *httptest.ResponseRecorder {
	t.Helper()
	reply := make(chan *httptest.ResponseRecorder, 1)
	go func() { reply <- endpointRequest(s, path, body) }()
	return awaitF11(t, reply, path)
}

func TestF11QueuedDisconnect(t *testing.T) {
	for _, action := range []string{"canceled before admission", "client exits", "new command", "shutdown"} {
		t.Run(action, func(t *testing.T) {
			life := &f11SlowLifeline{make(chan struct{}), make(chan struct{})}
			releaseStop := sync.OnceFunc(func() { close(life.release) })
			defer releaseStop()
			s := &service{
				state: "running", tun: true, tunActive: true, tunLife: life,
				desired: &ConnectRequest{URI: validVLESS},
			}
			// Pause a previous operation while it still owns the lifecycle.
			previous, _, finish := s.beginControl(t.Context())
			defer finish()
			if err := s.enterLifecycle(previous); err != nil {
				t.Fatal(err)
			}
			release := sync.OnceFunc(s.leaveLifecycle)
			defer release()

			ctx, cancel := context.WithCancel(t.Context())
			defer cancel()
			if action == "canceled before admission" {
				cancel()
			}
			req := httptest.NewRequestWithContext(ctx, http.MethodPost, "/v1/disconnect", nil)
			req.Header.Set("Authorization", "Bearer "+s.token)
			reply := make(chan *httptest.ResponseRecorder, 1)
			go func() {
				w := httptest.NewRecorder()
				s.handler(w, req)
				reply <- w
			}()
			if action == "canceled before admission" {
				if got := awaitF11(t, reply, "rejected disconnect"); got.Code != http.StatusConflict || previous.Err() != nil {
					t.Fatalf("a canceled request displaced the current operation: %d %s", got.Code, got.Body)
				}
				return
			}
			awaitF11(t, previous.Done(), "disconnect admission")
			cancel()

			switch action {
			case "client exits":
				release()
				releaseStop()
				got := awaitF11(t, reply, "accepted disconnect after HTTP cancellation")
				if got.Code != http.StatusOK || s.state != "disconnected" || s.tunLife != nil || s.desired != nil {
					t.Fatalf("abandoned disconnect left a session behind: %d %s", got.Code, got.Body)
				}
			case "new command":
				got := requestDuringF11Stop(t, s, "/v1/connect", ConnectRequest{URI: "invalid"})
				if got.Code != http.StatusBadRequest {
					t.Fatalf("unexpected replacement response: %d %s", got.Code, got.Body)
				}
				if got := awaitF11(t, reply, "superseded disconnect"); got.Code != http.StatusConflict || s.tunLife != life || s.state != "running" {
					t.Fatalf("superseded disconnect stopped the session: %d %s", got.Code, got.Body)
				}
			case "shutdown":
				done := make(chan error, 1)
				go func() { done <- s.shutdown() }()
				if got := awaitF11(t, reply, "disconnect superseded by shutdown"); got.Code != http.StatusConflict {
					t.Fatalf("queued disconnect completed during shutdown: %d %s", got.Code, got.Body)
				}
				release()
				awaitF11(t, life.started, "shutdown taking ownership")
				if got := requestDuringF11Stop(t, s, "/v1/reconnect", struct{}{}); got.Code != http.StatusConflict {
					t.Errorf("shutdown accepted a command: %d %s", got.Code, got.Body)
				}
				status := requestDuringF11Stop(t, s, "/v1/status", nil)
				if !strings.Contains(status.Body.String(), `"state":"disconnecting"`) {
					t.Errorf("shutdown lost its transition: %s", status.Body)
				}
				releaseStop()
				if err := awaitF11(t, done, "shutdown after supervisor release"); err != nil || s.state != "disconnected" || s.tunLife != nil {
					t.Fatalf("shutdown did not complete: state=%s err=%v", s.state, err)
				}
			}
		})
	}
}

func TestF11CrashCleanupCannotRearmSupersededRetry(t *testing.T) {
	for _, order := range []string{"lookup starts first", "cleanup starts first"} {
		t.Run(order, func(t *testing.T) {
			crashed := make(chan struct{})
			life := &f11SlowLifeline{make(chan struct{}), make(chan struct{})}
			release := sync.OnceFunc(func() { close(life.release) })
			defer release()
			started, fail := make(chan struct{}), make(chan struct{})
			dnsErr := errors.New("replacement lookup failed")
			s := &service{
				state: "running", tun: true, tunActive: true, tunLife: life,
				cmd: &exec.Cmd{}, done: crashed,
				desired: &ConnectRequest{URI: validVLESS, Settings: ConnectionSettings{Reconnect: true}},
				endpointLookup: func(ctx context.Context, _ string) (endpointAnswer, error) {
					close(started)
					select {
					case <-fail:
						return endpointAnswer{}, dnsErr
					case <-ctx.Done():
						return endpointAnswer{}, ctx.Err()
					}
				},
			}
			replacement := make(chan *httptest.ResponseRecorder, 1)
			connect := func() {
				go func() { replacement <- endpointRequest(s, "/v1/connect", ConnectRequest{URI: endpointTestURI()}) }()
				awaitF11(t, started, "replacement DNS")
			}
			if order == "lookup starts first" {
				connect()
			}
			close(crashed)
			done := make(chan struct{})
			go func() {
				defer close(done)
				s.inspectProcess()
			}()
			awaitF11(t, life.started, "crash cleanup")
			if order == "cleanup starts first" {
				connect()
			}
			close(fail)
			response := awaitF11(t, replacement, "replacement failed during cleanup")
			release()
			awaitF11(t, done, "monitor leaving crash cleanup")
			if response.Code != http.StatusBadRequest || !strings.Contains(response.Body.String(), dnsErr.Error()) {
				t.Fatalf("unexpected replacement response: %d %s", response.Code, response.Body)
			}
			status := endpointRequest(s, "/v1/status", nil)
			if !s.reconnectAt.IsZero() || !strings.Contains(status.Body.String(), dnsErr.Error()) {
				t.Fatalf("stale monitor republished the old failure or retry: retry=%v status=%s", s.reconnectAt, status.Body)
			}
			if s.cmd != nil || s.tunLife != nil {
				t.Fatal("superseded monitor did not finish cleanup")
			}
		})
	}
}

func TestF11CrashAfterCommitBeforeHTTPReturnSchedulesRetry(t *testing.T) {
	s := startupFixture(t)
	t.Cleanup(func() {
		if err := s.shutdown(); err != nil {
			t.Error(err)
		}
	})
	s.waitForStartup = func(context.Context, <-chan struct{}, <-chan struct{}) error { return nil }
	ctx, epoch, finish := s.beginControl(t.Context())
	defer finish()
	req := ConnectRequest{URI: validVLESS, Settings: ConnectionSettings{Reconnect: true}}
	if err := s.controlledConnect(ctx, epoch, req); err != nil {
		t.Fatal(err)
	}
	// Report a companion exit before the HTTP handler calls finish.
	s.xrayCmd, s.xrayDone = &exec.Cmd{}, make(chan struct{})
	close(s.xrayDone)
	s.inspectProcess()
	if s.reconnectAt.IsZero() || s.state != "error" || s.cmd != nil {
		t.Fatalf("lost ordinary crash retry: retry=%v state=%s", s.reconnectAt, s.state)
	}
}

func TestF11CrashAfterRejectedReplacementBeforeHTTPReturn(t *testing.T) {
	crashed := make(chan struct{})
	lookupErr := errors.New("replacement DNS unavailable")
	s := &service{
		state: "running", tun: true, cmd: &exec.Cmd{}, done: crashed,
		desired: &ConnectRequest{URI: validVLESS, Settings: ConnectionSettings{Reconnect: true}},
		endpointLookup: func(context.Context, string) (endpointAnswer, error) {
			return endpointAnswer{}, lookupErr
		},
	}
	ctx, epoch, finish := s.beginControl(t.Context())
	defer finish()
	if err := s.controlledConnect(ctx, epoch, ConnectRequest{URI: endpointTestURI()}); !errors.Is(err, lookupErr) {
		t.Fatalf("unexpected replacement error: %v", err)
	}
	// The old session survived preparation. Its crash while the handler
	// writes the rejection must still trigger the configured recovery.
	assertSessionSnapshot(t, s, "running", "", "", false)
	close(crashed)
	s.inspectProcess()
	if s.reconnectAt.IsZero() || s.cmd != nil || s.desired == nil || s.desired.URI != validVLESS {
		t.Fatalf("lost original session retry: retry=%v state=%s", s.reconnectAt, s.state)
	}
	assertSessionSnapshot(t, s, "error", "", "", true)
	stop := endpointRequest(s, "/v1/disconnect", struct{}{})
	if stop.Code != http.StatusOK || !s.reconnectAt.IsZero() || s.desired != nil {
		t.Fatalf("disconnect did not cancel recovery: %d %s", stop.Code, stop.Body)
	}
	assertSessionSnapshot(t, s, "disconnected", "", "", false)
}
