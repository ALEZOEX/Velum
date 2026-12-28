package main

import (
	"encoding/json"
	"net/netip"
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
