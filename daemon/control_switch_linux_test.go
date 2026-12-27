//go:build linux

package main

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"net/http"
	"net/http/httptest"
	"net/netip"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

func TestFailedRoutingSwitchKeepsRunningSession(t *testing.T) {
	for _, tc := range []struct {
		name    string
		dnsErr  error
		cancel  bool
		code    int
		message string
	}{
		{"DNS timeout", context.DeadlineExceeded, false, http.StatusBadRequest, context.DeadlineExceeded.Error()},
		{"DNS error", errors.New("fixture DNS failure"), false, http.StatusBadRequest, "fixture DNS failure"},
		{"late DNS success after cancellation", nil, true, http.StatusConflict, context.Canceled.Error()},
		{"missing routing database", nil, false, http.StatusBadRequest, "geoip:ru"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			s, pin := observedEndpoint(t)
			s.interfaceName = "lo"
			s.geoDir = filepath.Join(t.TempDir(), "empty-geo")
			s.activeProfile, s.activeSource, s.verified = "original", "local", true
			s.verifiedAt = time.Now()
			cmd := s.cmd
			original := &ConnectRequest{URI: endpointTestURI(), ProfileSource: "local", Settings: ConnectionSettings{RouteMode: "global"}}
			s.desired = original

			// A rules-only switch can resolve the same hostname to another IP.
			candidate := ConnectRequest{URI: original.URI, ProfileSource: "ab01ab01ab01ab01", Settings: ConnectionSettings{
				RouteMode: "rules", Rules: []RouteRule{{Action: "direct", Type: "geoip", Value: "ru"}},
			}}
			body, err := json.Marshal(candidate)
			if err != nil {
				t.Fatal(err)
			}
			ctx, cancel := context.WithCancel(t.Context())
			defer cancel()
			s.endpointLookup = func(_ context.Context, host string) (endpointAnswer, error) {
				if host != pin.Host {
					t.Fatalf("unexpected DNS host %q", host)
				}
				if tc.cancel {
					cancel()
				}
				return endpointAnswer{IPs: []netip.Addr{netip.MustParseAddr("192.0.2.2")}}, tc.dnsErr
			}
			req := httptest.NewRequestWithContext(ctx, http.MethodPost, "/v1/connect", bytes.NewReader(body))
			req.Header.Set("Authorization", "Bearer "+s.token)
			reply := httptest.NewRecorder()
			s.handler(reply, req)
			if reply.Code != tc.code || !strings.Contains(reply.Body.String(), tc.message) {
				t.Fatalf("unexpected switch result %d %s", reply.Code, reply.Body)
			}
			if s.cmd != cmd || !s.tunActive || s.endpoint != pin || pin.ctx.Err() != nil || pin.IP.String() != "127.0.0.1" {
				t.Fatal("switch replaced or released the running transport")
			}
			if s.desired != original || s.desired.Settings.RouteMode != "global" || len(s.desired.Settings.Rules) != 0 {
				t.Fatal("failed rules became the reconnect target")
			}
			assertSessionSnapshot(t, s, "running", "original", "local", false)
			status := endpointRequest(s, "/v1/status", nil)
			var view struct {
				State, ActiveProfile, Error string
				Verified                    bool
			}
			if err := json.Unmarshal(status.Body.Bytes(), &view); err != nil {
				t.Fatal(err)
			}
			if view.State != "running" || view.ActiveProfile != "original" || !view.Verified || tc.cancel && view.Error != "" {
				t.Fatalf("running status changed after rejected switch: %s", status.Body)
			}
		})
	}
}

func TestSupersededSwitchReportsCoreExit(t *testing.T) {
	s, pin := observedEndpoint(t)
	original := &ConnectRequest{URI: endpointTestURI()}
	s.desired, s.activeProfile, s.verified = original, "original", true
	s.verifiedAt = time.Now()
	s.done = make(chan struct{})
	cmd := s.cmd
	started, release := make(chan struct{}), make(chan struct{})
	s.endpointLookup = func(_ context.Context, host string) (endpointAnswer, error) {
		if host == pin.Host {
			close(started)
			<-release // The resolver returns after the newer command has failed.
			return endpointAnswer{}, errors.New("stale lookup")
		}
		return endpointAnswer{}, errors.New("unavailable")
	}
	first := make(chan *httptest.ResponseRecorder, 1)
	go func() { first <- endpointRequest(s, "/v1/connect", original) }()
	awaitF11(t, started, "original profile DNS")
	next := ConnectRequest{URI: strings.Replace(original.URI, pin.Host, "next.example", 1)}
	reply := endpointRequest(s, "/v1/connect", next)
	if reply.Code != http.StatusBadRequest || !strings.Contains(reply.Body.String(), `"state":"running"`) ||
		s.cmd != cmd || s.desired != original || s.endpoint != pin || pin.ctx.Err() != nil {
		t.Errorf("unavailable replacement disturbed the original profile: %d %s", reply.Code, reply.Body)
	}

	// The core exits between the two replies, before the next monitor tick.
	close(s.done)
	close(release)
	stale := awaitF11(t, first, "superseded switch")
	var view struct {
		State, EngineState string
		Verified           bool
	}
	if err := json.Unmarshal(stale.Body.Bytes(), &view); err != nil {
		t.Fatal(err)
	}
	if stale.Code != http.StatusConflict || view.State != "error" || view.EngineState != "error" || view.Verified {
		t.Fatalf("superseded switch reported stale core health: %d %s", stale.Code, stale.Body)
	}
	if s.controlGeneration != 2 || s.desired != original || !strings.Contains(s.lastError, "unavailable") {
		t.Fatal("late resolver changed the latest command or reconnect target")
	}
}

func TestProfileSourceF10Reconnect(t *testing.T) {
	s, pin := observedEndpoint(t)
	const source = "0123456789abcdef"
	s.desired = &ConnectRequest{URI: endpointTestURI(), ProfileSource: source}
	s.activeProfile, s.activeSource = "original", source
	// F10 has already observed an address change. Keep the fixture offline.
	pin.NeedsReconnect = true
	s.publishStatusLocked()
	assertSessionSnapshot(t, s, "running", "original", source, false)

	// Stop at DNS preparation, before any real TUN operation.
	s.endpointLookup = func(context.Context, string) (endpointAnswer, error) {
		assertSessionSnapshot(t, s, "running", "original", source, true)
		return endpointAnswer{}, errors.New("fixture DNS failure")
	}
	reply := endpointRequest(s, "/v1/reconnect", map[string]any{})
	if reply.Code != http.StatusBadRequest || !strings.Contains(reply.Body.String(), "fixture DNS failure") {
		t.Fatalf("unexpected reconnect reply %d %s", reply.Code, reply.Body)
	}
	assertSessionBody(t, reply.Body.Bytes(), "running", "original", source, false)
	assertSessionSnapshot(t, s, "running", "original", source, false)
}
