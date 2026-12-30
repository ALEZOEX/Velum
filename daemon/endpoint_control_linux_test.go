//go:build linux

package main

import (
	"context"
	"encoding/json"
	"errors"
	"net/http"
	"net/http/httptest"
	"net/netip"
	"os/exec"
	"strings"
	"testing"
	"time"
)

func endpointRequest(s *service, path string, body any) *httptest.ResponseRecorder {
	data, _ := json.Marshal(body)
	req := httptest.NewRequest("POST", path, strings.NewReader(string(data)))
	if body == nil {
		req = httptest.NewRequest("GET", path, nil)
	}
	req.Header.Set("Authorization", "Bearer "+s.token)
	response := httptest.NewRecorder()
	s.handler(response, req)
	return response
}
func endpointTestURI() string {
	return strings.Replace(validVLESS, "@192.0.2.1:", "@endpoint.example:", 1)
}
func TestEndpointConnectDisconnectCancelsBlockedDNS(t *testing.T) {
	for _, late := range []bool{false, true} {
		name := "cancelled resolver"
		if late {
			name = "late result"
		}
		t.Run(name, func(t *testing.T) {
			started, release := make(chan struct{}), make(chan struct{})
			s := &service{tun: true, interfaceName: "lo", state: "disconnected", token: "unit-token"}
			s.endpointLookup = func(ctx context.Context, _ string) (endpointAnswer, error) {
				close(started)
				if late {
					<-release
					return endpointAnswer{IPs: []netip.Addr{netip.MustParseAddr("127.0.0.1")}, TTL: time.Second}, nil
				}
				<-ctx.Done()
				return endpointAnswer{}, ctx.Err()
			}
			done := make(chan *httptest.ResponseRecorder, 1)
			go func() {
				done <- endpointRequest(s, "/v1/connect", ConnectRequest{URI: endpointTestURI(), ProfileSource: "local"})
			}()
			<-started
			assertSessionSnapshot(t, s, "disconnected", "", "", true)
			status := endpointRequest(s, "/v1/status", nil)
			if status.Code != 200 || !strings.Contains(status.Body.String(), "disconnected") {
				t.Fatalf("blocked DNS froze/widened state: %s", status.Body.String())
			}
			response := endpointRequest(s, "/v1/disconnect", map[string]any{})
			if response.Code != 200 {
				t.Fatalf("disconnect blocked by DNS: %s", response.Body.String())
			}
			if late {
				close(release)
			}
			select {
			case response := <-done:
				if response.Code != http.StatusConflict {
					t.Fatalf("stale command accepted: %d %s", response.Code, response.Body.String())
				}
			case <-time.After(time.Second):
				t.Fatal("cancelled DNS command did not finish")
			}
			assertSessionSnapshot(t, s, "disconnected", "", "", false)
			if s.cmd != nil || s.endpoint != nil || s.desired != nil || s.state != "disconnected" {
				t.Fatalf("late DNS changed final configuration: %+v", s.status())
			}
		})
	}
}
func TestEndpointStatusDoesNotWaitForLifecycle(t *testing.T) {
	s := &service{state: "running", token: "unit-token"}
	s.ensureStatusCache()
	s.mu.Lock()
	done := make(chan *httptest.ResponseRecorder, 1)
	go func() { done <- endpointRequest(s, "/v1/status", nil) }()
	select {
	case response := <-done:
		if response.Code != 200 || !strings.Contains(response.Body.String(), "running") {
			t.Fatal(response.Body.String())
		}
	case <-time.After(time.Second):
		s.mu.Unlock()
		t.Fatal("status waited for lifecycle I/O")
	}
	s.mu.Unlock()
}
func observedEndpoint(t *testing.T) (*service, *endpointPin) {
	t.Helper()
	ctx, cancel := context.WithCancel(context.Background())
	t.Cleanup(cancel)
	signature, e := endpointInterfaceSignature("lo")
	mustF2(t, e)
	pin := &endpointPin{Host: "endpoint.example", IP: netip.MustParseAddr("127.0.0.1"), Answers: []netip.Addr{netip.MustParseAddr("127.0.0.1")}, Interface: "lo", InterfaceSignature: signature, NextDNS: time.Now().Add(-time.Second), ctx: ctx, cancel: cancel}
	s := &service{tun: true, tunActive: true, interfaceName: "lo", endpoint: pin, cmd: &exec.Cmd{}, state: "running", token: "unit-token"}
	s.ensureStatusCache()
	return s, pin
}

func TestEndpointConfirmInterfaceDoesNotAdoptChanges(t *testing.T) {
	_, pin := observedEndpoint(t)
	if err := pin.confirmInterface("lo"); err != nil {
		t.Fatal(err)
	}
	if err := pin.confirmInterface("no/such/link"); err == nil {
		t.Fatal("disappeared interface accepted")
	}
	pin.InterfaceSignature = "previous-link"
	if err := pin.confirmInterface("lo"); err == nil || pin.InterfaceSignature != "previous-link" {
		t.Fatal("changed addresses or link identity silently adopted during startup")
	}
}

func TestEndpointRefreshAfterSuspend(t *testing.T) {
	s, pin := observedEndpoint(t)
	cmd, original := s.cmd, pin.IP
	replacement := netip.MustParseAddr("2001:db8::9")
	calls := 0
	s.endpointLookup = func(context.Context, string) (endpointAnswer, error) {
		calls++
		return endpointAnswer{IPs: []netip.Addr{replacement}, TTL: time.Minute}, nil
	}

	// Simulate suspend: wall time advances while the monotonic deadline
	// remains several minutes away. The uplink is initially unavailable.
	now := time.Now()
	pin.NextDNS = now.Add(5 * time.Minute)
	s.observeEndpointAt(t.Context(), now)
	signature := pin.InterfaceSignature
	pin.InterfaceSignature = "previous-link"
	resumed := now.Add(8 * time.Hour)
	s.observeEndpointAt(t.Context(), resumed)
	if calls != 0 || !pin.NeedsReconnect {
		t.Fatalf("unexpected DNS before expiry or while offline: calls=%d status=%v", calls, pin.status())
	}

	pin.InterfaceSignature = signature
	s.observeEndpointAt(t.Context(), resumed)
	if calls != 1 || !pin.NeedsReconnect || len(pin.Answers) != 1 || pin.Answers[0] != replacement {
		t.Fatalf("stale DNS after resume: calls=%d status=%v", calls, pin.status())
	}
	if pin.IP != original || s.endpoint != pin || s.cmd != cmd || !s.tunActive {
		t.Fatal("refresh replaced the active transport")
	}
}

func TestEndpointRefreshAfterClockRollback(t *testing.T) {
	s, pin := observedEndpoint(t)
	s.endpointLookup = func(context.Context, string) (endpointAnswer, error) {
		return endpointAnswer{IPs: []netip.Addr{pin.IP}, TTL: time.Minute}, nil
	}
	s.observeEndpointAt(t.Context(), time.Now().Add(-time.Hour))
	if pin.TTL != time.Minute {
		t.Fatal("wall clock rollback postponed an overdue monotonic refresh")
	}
}

func TestEndpointRefreshPreservesLivePinAndProtection(t *testing.T) {
	s, pin := observedEndpoint(t)
	cmd := s.cmd
	calls := 0
	s.endpointLookup = func(context.Context, string) (endpointAnswer, error) {
		calls++
		return endpointAnswer{IPs: []netip.Addr{netip.MustParseAddr("192.0.2.3")}, TTL: time.Second}, nil
	}
	s.observeEndpoint(context.Background())
	if !pin.NeedsReconnect || pin.IP.String() != "127.0.0.1" || s.cmd != cmd || !s.tunActive || s.state != "running" {
		t.Fatalf("refresh replaced/disabled live protection: %+v", s.statusView())
	}
	for range 5 {
		s.observeEndpoint(context.Background())
	}
	if calls != 1 {
		t.Fatalf("DNS polled on statistics ticks instead of expiry: %d", calls)
	}
	response := endpointRequest(s, "/v1/status", nil)
	if !strings.Contains(response.Body.String(), "переподключение") || !strings.Contains(response.Body.String(), `"needsReconnect":true`) {
		t.Fatal(response.Body.String())
	}
}
func TestEndpointDNSFailureAndRecoveryDoNotReleaseTUN(t *testing.T) {
	for _, failure := range []string{"NXDOMAIN", "SERVFAIL", "timeout"} {
		t.Run(failure, func(t *testing.T) {
			s, pin := observedEndpoint(t)
			cmd := s.cmd
			s.endpointLookup = func(context.Context, string) (endpointAnswer, error) { return endpointAnswer{}, errors.New(failure) }
			s.observeEndpoint(context.Background())
			if pin.DNSErrors != 1 || !strings.Contains(pin.Message, failure) || s.cmd != cmd || !s.tunActive {
				t.Fatal("DNS error lost protection or diagnostics")
			}
			pin.NextDNS = time.Now().Add(-time.Second)
			s.endpointLookup = func(context.Context, string) (endpointAnswer, error) {
				return endpointAnswer{IPs: []netip.Addr{pin.IP}, TTL: time.Second}, nil
			}
			s.observeEndpoint(context.Background())
			if pin.DNSErrors != 0 || pin.Message != "" || s.cmd != cmd || !s.tunActive {
				t.Fatal("DNS recovery did not preserve the live session")
			}
		})
	}
}
func TestEndpointAddressSetAndUnsafeAnswers(t *testing.T) {
	s, pin := observedEndpoint(t)
	s.endpointLookup = func(context.Context, string) (endpointAnswer, error) {
		return endpointAnswer{IPs: []netip.Addr{netip.MustParseAddr("2001:db8::2"), pin.IP, netip.MustParseAddr("192.0.2.2")}, TTL: time.Second}, nil
	}
	s.observeEndpoint(context.Background())
	if pin.NeedsReconnect {
		t.Fatal("round-robin set invalidated a still-present pin")
	}
	pin.NextDNS = time.Now().Add(-time.Second)
	s.endpointLookup = func(context.Context, string) (endpointAnswer, error) {
		return endpointAnswer{IPs: []netip.Addr{netip.MustParseAddr("172.28.0.2")}, TTL: time.Second}, nil
	}
	s.observeEndpoint(context.Background())
	if pin.IP.String() != "127.0.0.1" || pin.DNSErrors != 1 || !s.tunActive {
		t.Fatal("unsafe answer was adopted")
	}
}
func TestEndpointLiteralSkipsDNSAndInterfaceChangeRetainsTUN(t *testing.T) {
	s, pin := observedEndpoint(t)
	pin.Host = pin.IP.String()
	pin.NextDNS = time.Time{}
	s.endpointLookup = func(context.Context, string) (endpointAnswer, error) {
		t.Error("literal endpoint was resolved")
		return endpointAnswer{}, nil
	}
	s.observeEndpoint(context.Background())
	pin.InterfaceSignature = "changed"
	s.observeEndpoint(context.Background())
	if !pin.NeedsReconnect || !s.tunActive || s.cmd == nil {
		t.Fatal("interface change silently removed protection")
	}
}

func TestEndpointExplicitInterfaceLosesRoute(t *testing.T) {
	for _, tc := range []struct {
		name     string
		settings bool
	}{
		{"daemon interface", false},
		{"profile interface", true},
	} {
		t.Run(tc.name, func(t *testing.T) {
			s, pin := observedEndpoint(t)
			if tc.settings {
				s.interfaceName = ""
				s.desired = &ConnectRequest{Settings: ConnectionSettings{Interface: "lo"}}
			}
			// lo is up with an unchanged signature but cannot carry this peer.
			pin.IP = netip.MustParseAddr("2001:db8::1")
			pin.Host, pin.Answers, pin.NextDNS = pin.IP.String(), []netip.Addr{pin.IP}, time.Time{}
			delay := int64(7)
			s.verified, s.latencyMs = true, &delay
			cmd := s.cmd
			s.observeEndpoint(t.Context())
			if !pin.NeedsReconnect || pin.Message == "" || s.verified || s.latencyMs != nil {
				t.Fatalf("unusable path still reported healthy: %+v", s.statusView())
			}
			if !s.tunActive || s.cmd != cmd || s.endpoint != pin || s.state != "running" || pin.ctx.Err() != nil {
				t.Fatal("observer tore down the active session")
			}
		})
	}
}

func TestEndpointLossDuringHealthCheckDiscardsResult(t *testing.T) {
	for _, tc := range []struct {
		name       string
		recover    bool
		dnsFailure bool
	}{
		{name: "unusable route"},
		{name: "uplink recovered before reply", recover: true},
		{name: "DNS recovered before reply", recover: true, dnsFailure: true},
	} {
		t.Run(tc.name, func(t *testing.T) {
			s, pin := observedEndpoint(t)
			pin.NextDNS = time.Time{}
			if !tc.recover {
				pin.IP = netip.MustParseAddr("2001:db8::1") // Cannot use lo.
				pin.Host, pin.Answers = pin.IP.String(), []netip.Addr{pin.IP}
			}
			started, release := make(chan struct{}, 1), make(chan struct{})
			api := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
				started <- struct{}{}
				select {
				case <-release:
				case <-t.Context().Done():
					return
				}
				_, _ = w.Write([]byte(`{"delay":7}`))
			}))
			t.Cleanup(api.Close)
			s.apiAddress, s.apiSecret = strings.TrimPrefix(api.URL, "http://"), "session"
			reply := make(chan *httptest.ResponseRecorder, 1)
			go func() { reply <- endpointRequest(s, "/v1/check", map[string]any{}) }()
			awaitF11(t, started, "core health request")
			signature := pin.InterfaceSignature
			if tc.dnsFailure {
				pin.NextDNS = time.Now().Add(-time.Second)
				s.endpointLookup = func(context.Context, string) (endpointAnswer, error) {
					return endpointAnswer{}, errors.New("SERVFAIL")
				}
			} else if tc.recover {
				pin.InterfaceSignature = "previous-link"
			}
			s.observeEndpoint(t.Context())
			if tc.dnsFailure {
				if pin.DNSErrors != 1 || pin.NeedsReconnect {
					t.Error("observer missed DNS failure or invalidated the live pin")
				}
				pin.NextDNS = time.Now().Add(-time.Second)
				s.endpointLookup = func(context.Context, string) (endpointAnswer, error) {
					return endpointAnswer{IPs: []netip.Addr{pin.IP}, TTL: time.Minute}, nil
				}
			} else if !pin.NeedsReconnect {
				t.Error("observer missed the uplink failure")
			}
			if tc.recover {
				pin.InterfaceSignature = signature
				s.observeEndpoint(t.Context())
				if pin.NeedsReconnect || pin.DNSErrors != 0 {
					t.Error("observer missed endpoint recovery")
				}
			}
			close(release)
			result := awaitF11(t, reply, "health response")
			if result.Code != http.StatusConflict || s.verified || s.latencyMs != nil || s.state != "running" || s.endpoint != pin {
				t.Fatalf("stale health result accepted: %d %s", result.Code, result.Body)
			}
			next := endpointRequest(s, "/v1/check", map[string]any{})
			if tc.recover {
				if next.Code != http.StatusOK || !s.verified || s.latencyMs == nil || *s.latencyMs != 7 {
					t.Fatalf("fresh check after recovery failed: %d %s", next.Code, next.Body)
				}
			} else if next.Code != http.StatusBadRequest || !strings.Contains(next.Body.String(), pin.Message) || len(started) != 0 || s.verified || s.latencyMs != nil {
				t.Fatalf("check ignored a known route failure: %d %s", next.Code, next.Body)
			}
		})
	}
}

func TestEndpointLateObservationCannotAffectNewSession(t *testing.T) {
	s, pin := observedEndpoint(t)
	started, release, done := make(chan struct{}), make(chan struct{}), make(chan struct{})
	s.endpointLookup = func(context.Context, string) (endpointAnswer, error) {
		close(started)
		<-release
		return endpointAnswer{IPs: []netip.Addr{netip.MustParseAddr("192.0.2.9")}, TTL: time.Second}, nil
	}
	go func() { defer close(done); s.observeEndpoint(context.Background()) }()
	<-started
	s.mu.Lock()
	pin.cancel()
	s.endpoint = nil
	s.cmd = nil
	s.state = "disconnected"
	s.publishStatusLocked()
	s.mu.Unlock()
	close(release)
	<-done
	if s.state != "disconnected" || s.endpoint != nil || pin.NeedsReconnect {
		t.Fatal("late observation overwrote the newer command")
	}
}

func TestEndpointManualCommandTakesPriorityOverCrashRetry(t *testing.T) {
	s := &service{state: "disconnected"}
	pending, epoch, finish := s.beginControl(context.Background())
	defer finish()
	s.automaticReconnect(context.Background(), epoch, ConnectRequest{URI: "bad URI"}, 1)
	if s.reconnectAttempts != 0 || s.state != "disconnected" {
		t.Errorf("crash retry superseded a manual command: %v", s.statusView())
	}
	_, _, finishDisconnect := s.beginControl(context.Background())
	defer finishDisconnect()
	if pending.Err() == nil {
		t.Fatal("Disconnect did not cancel the pending manual command")
	}
}

func TestEndpointCancelledCandidateKeepsExistingConnection(t *testing.T) {
	started, release := make(chan struct{}), make(chan struct{})
	oldCore := &exec.Cmd{}
	oldDone := make(chan struct{})
	s := &service{dir: t.TempDir(), core: "/usr/bin/true", tun: true, interfaceName: "lo", cmd: oldCore, done: oldDone, state: "running"}
	s.tunPreflight = func(map[string]any) error {
		select {
		case <-started:
			return errors.New("reached second preflight after cancellation")
		default:
		}
		close(started)
		<-release
		return nil
	}
	ctx, epoch, finish := s.beginControl(context.Background())
	defer finish()
	done := make(chan error, 1)
	go func() { done <- s.controlledConnect(ctx, epoch, ConnectRequest{URI: validVLESS}) }()
	select {
	case <-started:
	case err := <-done:
		t.Fatalf("preflight was not reached: %v", err)
	case <-time.After(2 * time.Second):
		t.Fatal("preflight did not start")
	}
	_, _, finishNext := s.beginControl(context.Background())
	defer finishNext()
	close(release)
	if !errors.Is(<-done, context.Canceled) || s.cmd != oldCore || s.state != "running" {
		t.Fatalf("superseded candidate tore down original connection: %v", s.statusView())
	}
}

func TestEndpointStaleHealthCheckCannotBlockDisconnectOrVerifyNewSession(t *testing.T) {
	started, release := make(chan struct{}), make(chan struct{})
	api := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		close(started)
		<-release
		_, _ = w.Write([]byte(`{"delay":5}`))
	}))
	defer api.Close()
	s := &service{state: "running", apiAddress: strings.TrimPrefix(api.URL, "http://"), apiSecret: "session-one"}
	check := make(chan *httptest.ResponseRecorder, 1)
	go func() { check <- endpointRequest(s, "/v1/check", map[string]any{}) }()
	<-started
	disconnect := make(chan *httptest.ResponseRecorder, 1)
	go func() { disconnect <- endpointRequest(s, "/v1/disconnect", map[string]any{}) }()
	select {
	case response := <-disconnect:
		if response.Code != 200 {
			t.Error(response.Body.String())
		}
	case <-time.After(time.Second):
		close(release)
		<-check
		<-disconnect
		t.Fatal("slow health check blocked disconnect")
	}
	close(release)
	if response := <-check; response.Code != http.StatusConflict || s.verified || s.state != "disconnected" || s.lastError != "" {
		t.Fatalf("stale health check modified state: %d %+v", response.Code, s.statusView())
	}
}

func TestEndpointReconnectPlansNextAdvertisedAddress(t *testing.T) {
	s, live := observedEndpoint(t)
	cmd := s.cmd
	other := netip.MustParseAddr("192.0.2.2")
	s.endpointLookup = func(context.Context, string) (endpointAnswer, error) {
		return endpointAnswer{IPs: []netip.Addr{other, live.IP}, TTL: time.Minute}, nil
	}
	plan, err := s.prepareEndpoint(context.Background(), ConnectRequest{URI: endpointTestURI()})
	if err != nil {
		t.Fatal(err)
	}
	defer plan.cancel()
	if plan.IP != other || s.endpoint != live || s.cmd != cmd || !s.tunActive {
		t.Fatalf("planning replaced live transport or retained its IP: %v", plan.status())
	}
}

func TestEndpointPinReturnsBeforeReconnect(t *testing.T) {
	s, live := observedEndpoint(t)
	cmd := s.cmd
	other := netip.MustParseAddr("192.0.2.3")
	answers := []netip.Addr{other}
	s.endpointLookup = func(context.Context, string) (endpointAnswer, error) {
		return endpointAnswer{IPs: answers, TTL: time.Minute}, nil
	}
	s.observeEndpoint(context.Background())
	if !live.NeedsReconnect {
		t.Fatal("missing reconnect indication when IP vanished")
	}
	answers = append(answers, live.IP)
	live.NextDNS = time.Now().Add(-time.Second)
	s.observeEndpoint(context.Background())
	if live.NeedsReconnect || live.Message != "" || s.endpoint != live || s.cmd != cmd || !s.tunActive {
		t.Fatalf("returning pinned IP left stale error or replaced transport: %v", s.statusView())
	}
}

type endpointLifeline func() error

func (f endpointLifeline) Close() error { return f() }

func TestEndpointStopWaitsForXrayBeforeReleasingOwnedRoutes(t *testing.T) {
	cmd := exec.Command("sleep", "30")
	if err := cmd.Start(); err != nil {
		t.Fatal(err)
	}
	done := make(chan struct{})
	go func() { _ = cmd.Wait(); close(done) }()
	t.Cleanup(func() { _ = cmd.Process.Kill(); <-done })
	released := false
	s := &service{xrayCmd: cmd, xrayDone: done, tunLife: endpointLifeline(func() error {
		select {
		case <-done:
			released = true
		default:
			t.Error("live Xray transport lost its owned route")
		}
		return nil
	})}
	s.stopCore()
	if !released || s.xrayCmd != nil {
		t.Fatal("stop did not reap Xray before route cleanup")
	}
}

func TestEndpointRepeatedCrashExhaustsAutomaticRecovery(t *testing.T) {
	for _, last := range []string{"DNS failure", "early exit"} {
		t.Run(last, func(t *testing.T) {
			s, pin := observedEndpoint(t)
			s.desired = &ConnectRequest{URI: endpointTestURI(), Settings: ConnectionSettings{Reconnect: true}}
			s.endpointLookup = func(context.Context, string) (endpointAnswer, error) {
				return endpointAnswer{}, errors.New("DNS offline")
			}
			crash := func() {
				t.Helper()
				releases := 0
				s.tunLife = endpointLifeline(func() error { releases++; return nil })
				s.done = make(chan struct{})
				pin.InterfaceSignature = "previous uplink"
				s.observeEndpoint(t.Context())
				if !pin.NeedsReconnect || releases != 0 || !s.tunActive {
					t.Fatal("network loss must warn and retain the live TUN")
				}
				close(s.done)
				s.inspectProcess()
				if releases != 1 || s.state != "error" || s.cmd != nil || s.endpoint != nil || s.desired == nil {
					t.Fatalf("failed crash cleanup: %v", s.statusView())
				}
			}
			failDNS := func() {
				t.Helper()
				if s.reconnectAt.IsZero() {
					t.Fatalf("lost retry after %d attempts", s.reconnectAttempts)
				}
				s.automaticReconnect(t.Context(), s.controlGeneration, *s.desired, s.reconnectAttempts+1)
			}
			crash()
			if last == "early exit" {
				for range 4 {
					failDNS()
				}
			}
			if s.reconnectAt.IsZero() {
				t.Fatal("first crash did not lead to another attempt")
			}
			// Stub the successful TUN restart without touching the host's routes.
			// The monitor keeps the attempt count until 30 seconds of stability.
			restarted, next := observedEndpoint(t)
			pin = next
			s.cmd, s.done, s.endpoint, s.state, s.tunActive = restarted.cmd, nil, pin, "running", true
			s.reconnectAt = time.Time{}
			s.reconnectAttempts++
			crash()
			cause := "ядро неожиданно завершилось"
			if last == "DNS failure" {
				cause = "DNS offline"
				for range 4 {
					failDNS()
				}
			}
			status := endpointRequest(s, "/v1/status", nil).Body.String()
			if !s.reconnectAt.IsZero() || !strings.Contains(status, cause) || !strings.Contains(status, "вручную") {
				t.Fatalf("expected exhausted retries with cause and manual recovery advice: %s", status)
			}
			assertSessionSnapshot(t, s, "error", "", "", true)
		})
	}
}
