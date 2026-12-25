package main

import (
	"encoding/json"
	"net/http"
	"sort"
	"strings"

	"velum/daemon/geodata"
)

// Never decode hosts, sockets or process paths from Clash metadata. Rule
// descriptions are diagnostic strings, not a stable ID or user-facing log.
type trackedRoute struct {
	Rule   string   `json:"rule"`
	Chains []string `json:"chains"`
}
type routeGroup struct {
	Kind   string `json:"kind"`
	Action string `json:"action"`
	Count  int    `json:"count"`
}

func routeKind(rule string) string {
	if rule == "final" {
		return "final"
	}
	selector, _, ok := strings.Cut(rule, " => ")
	if !ok {
		return "unknown"
	}
	key, value, _ := strings.Cut(selector, "=")
	switch key {
	case "rule_set":
		if _, ok := geodata.Lookup(value); ok {
			return value
		}
	case "domain":
		return "domainExact"
	case "domain_suffix":
		return "domain"
	case "process_name", "process_path":
		return "process"
	case "port", "port_range":
		return "port"
	case "ip_cidr":
		return "cidr"
	case "network", "protocol":
		return "protocol"
	}
	return "unknown"
}
func summarizeRoutes(items []trackedRoute) []routeGroup {
	counts := map[[2]string]int{}
	for _, c := range items {
		action := "unknown"
		if len(c.Chains) == 1 && (c.Chains[0] == "direct" || c.Chains[0] == "proxy") {
			action = c.Chains[0]
		}
		counts[[2]string{routeKind(c.Rule), action}]++
	}
	groups := make([]routeGroup, 0, len(counts))
	for k, n := range counts {
		groups = append(groups, routeGroup{k[0], k[1], n})
	}
	sort.Slice(groups, func(i, j int) bool {
		a, b := groups[i], groups[j]
		if a.Kind == b.Kind {
			return a.Action < b.Action
		}
		return a.Kind < b.Kind
	})
	return groups
}

// On-demand only. Reject responses from a replaced session, including
// changes while the loopback HTTP request was pending.
func (s *service) liveRoutes(w http.ResponseWriter, r *http.Request) {
	s.mu.Lock()
	address, secret, active := s.apiAddress, s.apiSecret, s.state == "running" && s.deadCoreLocked() == ""
	s.mu.Unlock()
	var data struct {
		Connections *[]trackedRoute `json:"connections"`
	}
	if !active || address == "" || secret == "" {
		writeRouteFailure(w, http.StatusConflict)
		return
	}
	if coreRequest(r.Context(), address, secret, "/connections", &data) != nil || data.Connections == nil {
		writeRouteFailure(w, http.StatusServiceUnavailable)
		return
	}
	groups := summarizeRoutes(*data.Connections)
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
