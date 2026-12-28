package main

import (
	"encoding/json"
	"net/http"
	"strings"

	"velum/daemon/routediag"
)

// Never decode hosts, sockets or process paths from Clash metadata. Rule
// descriptions are diagnostic strings, not a stable ID or user-facing log.
type trackedRoute struct {
	Rule   string   `json:"rule"`
	Chains []string `json:"chains"`
}

func routeKind(rule string) string {
	if rule == "final" {
		return "final"
	}
	selector, _, ok := strings.Cut(rule, " => ")
	if !ok {
		return "unknown"
	}
	// ProtectMixedNames replays rules behind this exact guard. With no
	// third condition it supplies the default route for named requests.
	const named = "inbound=local && !(ip_version=4 || ip_version=6)"
	if selector == named {
		return "final"
	}
	selector = strings.TrimPrefix(selector, named+" && ")
	// Desktop process paths can contain spaces.
	key, value, _ := strings.Cut(selector, "=")
	if (key == "process_name" || key == "process_path") && value != "" {
		return "process"
	}
	return routediag.Kind(selector)
}

func summarizeRoutes(items []*trackedRoute) ([]routediag.Group, bool) {
	counts := make(routediag.Counts)
	for _, c := range items {
		if c == nil {
			return nil, false
		}
		counts.Add(routeKind(c.Rule), c.Chains)
	}
	return counts.Entries(), true
}

// On-demand only. Reject responses from a replaced session, including
// changes while the loopback HTTP request was pending.
func (s *service) liveRoutes(w http.ResponseWriter, r *http.Request) {
	s.mu.Lock()
	address, secret, active := s.apiAddress, s.apiSecret, s.state == "running" && s.deadCoreLocked() == ""
	s.mu.Unlock()
	var data struct {
		Connections []*trackedRoute `json:"connections"`
	}
	if !active || address == "" || secret == "" {
		writeRouteFailure(w, http.StatusConflict)
		return
	}
	if coreRequest(r.Context(), address, secret, "/connections", &data) != nil || data.Connections == nil {
		writeRouteFailure(w, http.StatusServiceUnavailable)
		return
	}
	groups, ok := summarizeRoutes(data.Connections)
	if !ok {
		writeRouteFailure(w, http.StatusServiceUnavailable)
		return
	}
	s.mu.Lock()
	current := s.state == "running" && s.apiSecret == secret && s.apiAddress == address && s.deadCoreLocked() == ""
	s.mu.Unlock()
	if !current {
		writeRouteFailure(w, http.StatusConflict)
		return
	}
	_ = json.NewEncoder(w).Encode(map[string]any{"entries": groups})
}

func writeRouteFailure(w http.ResponseWriter, status int) {
	w.WriteHeader(status)
	_ = json.NewEncoder(w).Encode(map[string]string{"error": "Список соединений недоступен. Проверьте состояние VPN."})
}
