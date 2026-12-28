package main

import (
	"encoding/json"
	"net/netip"
	"os/exec"
	"strings"
	"testing"
)

func TestEndpointReconnectWarningSurvivesEarlierCheckError(t *testing.T) {
	// A failed HTTPS check leaves lastError populated. A later observation
	// can require a reconnect while the old core is still running.
	const warning = "Маршрут к endpoint изменился. Переподключитесь."
	s := &service{
		state:     "running",
		tun:       true,
		tunActive: true,
		lastError: "Проверка HTTPS через выбранный сервер не прошла",
		endpoint: &endpointPin{
			Host:           "peer.invalid",
			IP:             netip.MustParseAddr("192.0.2.17"),
			NeedsReconnect: true,
			Message:        warning,
		},
	}
	s.publishStatusLocked()
	var snapshot struct {
		Error string `json:"error"`
	}
	if err := json.Unmarshal(s.cachedStatus(), &snapshot); err != nil {
		t.Fatal(err)
	}
	// The desktop client reads the top-level error on every status poll.
	if !strings.Contains(snapshot.Error, warning) {
		t.Fatalf("status hides the current reconnect warning: %q", snapshot.Error)
	}
}

func TestEndpointReconnectWarningLifecycle(t *testing.T) {
	const failure = "Проверка HTTPS через выбранный сервер не прошла"
	const warning = "Маршрут к endpoint изменился. Переподключитесь."
	pin := &endpointPin{NeedsReconnect: true, Message: warning}
	s := &service{state: "running", lastError: failure, endpoint: pin}
	for i := 0; i < 2; i++ {
		message := s.statusView()["error"].(string)
		if strings.Count(message, warning) != 1 || !strings.Contains(message, failure) {
			t.Fatalf("unexpected combined status: %q", message)
		}
	}

	pin.NeedsReconnect, pin.Message = false, ""
	if got := s.statusView()["error"]; got != failure {
		t.Fatalf("after route recovery: %q", got)
	}
	s.lastError = ""
	if got := s.statusView()["error"]; got != "" {
		t.Fatalf("after successful check: %q", got)
	}
}

func TestEndpointReconnectWarningDoesNotMaskCoreExit(t *testing.T) {
	done := make(chan struct{})
	close(done)
	s := &service{
		state: "running", cmd: &exec.Cmd{}, done: done,
		endpoint: &endpointPin{NeedsReconnect: true, Message: "Переподключитесь."},
	}
	view := s.statusView()
	if view["state"] != "error" || view["error"] != s.deadCoreLocked() {
		t.Fatalf("unexpected exit status: %v", view)
	}
}
