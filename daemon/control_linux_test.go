//go:build linux

package main

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"net/http"
	"os/exec"
	"testing"
)

// Force the non-blocking GET path to read the last published JSON, without
// a fresh statusView call masking a missed publication.
func assertSessionSnapshot(t *testing.T, s *service, state, profile, source string, pending bool) {
	t.Helper()
	s.ensureStatusCache()
	s.mu.Lock()
	defer s.mu.Unlock()
	reply := endpointRequest(s, "/v1/status", nil)
	assertSessionBody(t, reply.Body.Bytes(), state, profile, source, pending)
}

func assertSessionBody(t *testing.T, data []byte, state, profile, source string, pending bool) {
	t.Helper()
	var got map[string]any
	if err := json.Unmarshal(data, &got); err != nil {
		t.Fatal(err)
	}
	if got["profileSourceSupported"] != true || got["connectionPending"] != pending ||
		got["state"] != state || got["activeProfile"] != profile || got["activeSource"] != source {
		t.Fatalf("want state=%q profile=%q source=%q pending=%t, got %s", state, profile, source, pending, data)
	}
}

func TestProfileSourceSession(t *testing.T) {
	s := startupFixture(t)
	t.Cleanup(func() {
		if err := s.shutdown(); err != nil {
			t.Error(err)
		}
	})
	s.waitForStartup = func(context.Context, <-chan struct{}, <-chan struct{}) error { return nil }
	digest := sha256.Sum256([]byte(validVLESS))
	profile := hex.EncodeToString(digest[:8])
	assertSessionBody(t, endpointRequest(s, "/v1/status", nil).Body.Bytes(), "disconnected", "", "", false)
	for _, source := range []profileSource{"", "local", "0123456789abcdef", "abcdef0123456789", "abcdef0123456789"} {
		req := ConnectRequest{URI: validVLESS, ProfileSource: source, Settings: ConnectionSettings{Reconnect: true}}
		reply := endpointRequest(s, "/v1/connect", req)
		if reply.Code != http.StatusOK {
			t.Fatal(reply.Body)
		}
		assertSessionBody(t, reply.Body.Bytes(), "running", profile, string(source), false)
		assertSessionSnapshot(t, s, "running", profile, string(source), false)
	}

	const last = "abcdef0123456789"
	cmd := s.cmd
	epoch := s.controlGeneration
	for _, bad := range []any{nil, 42, true, "LOCAL", " local", "local ", "0123456789abcde", "0123456789abcdef0", "0123456789abcdeF", "0123456789abcdeg"} {
		reply := endpointRequest(s, "/v1/connect", map[string]any{"uri": validVLESS, "profileSource": bad})
		if reply.Code != http.StatusBadRequest || s.cmd != cmd || s.controlGeneration != epoch {
			t.Fatalf("invalid source %v admitted: %d %s", bad, reply.Code, reply.Body)
		}
		assertSessionBody(t, reply.Body.Bytes(), "running", profile, last, false)
	}
	reply := endpointRequest(s, "/v1/reconnect", map[string]any{})
	if reply.Code != http.StatusOK {
		t.Fatal(reply.Body)
	}
	assertSessionBody(t, reply.Body.Bytes(), "running", profile, last, false)

	// A companion failure triggers the normal monitor cleanup and retry.
	s.xrayCmd, s.xrayDone = &exec.Cmd{}, make(chan struct{})
	close(s.xrayDone)
	s.inspectProcess()
	assertSessionSnapshot(t, s, "error", "", "", true)
	s.automaticReconnect(t.Context(), s.controlGeneration, *s.desired, 1)
	assertSessionSnapshot(t, s, "running", profile, last, false)
	legacy := endpointRequest(s, "/v1/connect", map[string]any{"uri": validVLESS, "profileSource": ""})
	assertSessionBody(t, legacy.Body.Bytes(), "running", profile, "", false)
	// Even without automatic retries a failed session is a manual reconnect target.
	s.xrayCmd, s.xrayDone = &exec.Cmd{}, make(chan struct{})
	close(s.xrayDone)
	s.inspectProcess()
	assertSessionSnapshot(t, s, "error", "", "", true)
	stop := endpointRequest(s, "/v1/disconnect", map[string]any{})
	assertSessionBody(t, stop.Body.Bytes(), "disconnected", "", "", false)
	assertSessionSnapshot(t, s, "disconnected", "", "", false)
}

func TestActiveRuleDigest(t *testing.T) {
	s := startupFixture(t)
	t.Cleanup(func() {
		if err := s.shutdown(); err != nil {
			t.Error(err)
		}
	})
	s.waitForStartup = func(context.Context, <-chan struct{}, <-chan struct{}) error { return nil }
	check := func(path string, body any, code int, want string) {
		t.Helper()
		reply := endpointRequest(s, path, body)
		var view map[string]any
		if reply.Code != code || json.Unmarshal(reply.Body.Bytes(), &view) != nil || view["activeRuleDigest"] != want {
			t.Fatalf("%s want %d digest %q, got %d %s", path, code, want, reply.Code, reply.Body)
		}
	}
	const original = "6f9437b46e9bd3c74f3385f78e77344aa265c3a765639194a2888f1854dd7c59"
	const reordered = "3f168189a5da24a07aa7f9a34bdedeec4ef79efef5ef50efbbb9346eae5a8ad7"
	rules := []RouteRule{
		{Action: "direct", Type: "domain", Value: "edge.invalid"},
		{Action: "proxy", Type: "protocol", Value: "tcp"},
		{Action: "proxy", Type: "protocol", Value: "udp"},
	}
	req := ConnectRequest{URI: validVLESS, ProfileSource: "0123456789abcdef", Settings: ConnectionSettings{RouteMode: "rules", Rules: rules}}
	check("/v1/status", nil, http.StatusOK, "")
	check("/v1/connect", req, http.StatusOK, original)
	check("/v1/status", nil, http.StatusOK, original)
	rules[1], rules[2] = rules[2], rules[1]
	rules[0].Action = "invalid"
	check("/v1/connect", req, http.StatusBadRequest, original)
	check("/v1/status", nil, http.StatusOK, original)
	rules[0].Action = "direct"
	check("/v1/connect", req, http.StatusOK, reordered)
	check("/v1/reconnect", map[string]any{}, http.StatusOK, reordered)

	// A dead core must stop reporting rules before the monitor clears its identity.
	s.xrayCmd, s.xrayDone = &exec.Cmd{}, make(chan struct{})
	close(s.xrayDone)
	check("/v1/status", nil, http.StatusOK, "")
	s.inspectProcess()
	check("/v1/reconnect", map[string]any{}, http.StatusOK, reordered)
	check("/v1/disconnect", map[string]any{}, http.StatusOK, "")
	check("/v1/status", nil, http.StatusOK, "")
}
