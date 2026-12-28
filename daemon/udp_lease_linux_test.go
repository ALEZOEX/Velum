package main

import (
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"runtime/debug"
	"testing"
)

func TestLinuxTunUDPLeaseStatus(t *testing.T) {
	const core = "github.com/sagernet/sing-box/cmd/sing-box"
	const sing = "github.com/sagernet/sing"
	const version = "v0.7.13"
	local := &debug.Module{Path: "./velum-sing", Version: "(devel)"}
	for _, tc := range []struct {
		name, path, dep, version string
		replace                  *debug.Module
		tun, want                bool
	}{
		{"patched", core, sing, version, local, true, true},
		{"proxy only", core, sing, version, local, false, false},
		{"stock", core, sing, version, nil, true, false},
		{"wrong command", core + "-test", sing, version, local, true, false},
		{"wrong dependency", core, sing + "-tun", version, local, true, false},
		{"wrong version", core, sing, "v0.7.12", local, true, false},
		{"wrong fork", core, sing, version, &debug.Module{Path: "./other", Version: "(devel)"}, true, false},
		{"wrong replacement version", core, sing, version, &debug.Module{Path: "./velum-sing", Version: version}, true, false},
	} {
		t.Run(tc.name, func(t *testing.T) {
			info := &debug.BuildInfo{Path: tc.path, Deps: []*debug.Module{{Path: tc.dep, Version: tc.version, Replace: tc.replace}}}
			s := &service{token: "test", tun: tc.tun, linuxTunUDPLease: hasLinuxTunUDPLease(info), state: "disconnected"}
			r := httptest.NewRequest(http.MethodGet, "/v1/status", nil)
			r.Header.Set("Authorization", "Bearer test")
			w := httptest.NewRecorder()
			s.handler(w, r)
			var view map[string]any
			if w.Code != http.StatusOK || json.Unmarshal(w.Body.Bytes(), &view) != nil || view["linuxTunUdpLease"] != tc.want {
				t.Fatalf("status %d lease %v, want %v", w.Code, view["linuxTunUdpLease"], tc.want)
			}
			req := selectedRequest()
			req.RequireLinuxTunUDPLease = true
			if err := s.validateProcessRouteGuard(req); (err == nil) != tc.want {
				t.Fatalf("admission error %v, want supported=%v", err, tc.want)
			}
		})
	}
	if hasLinuxTunUDPLease(nil) {
		t.Fatal("missing metadata accepted")
	}
}

func TestLinuxTunUDPLeaseScope(t *testing.T) {
	s := &service{tun: true}
	req := ConnectRequest{Settings: ConnectionSettings{RouteMode: "rules", Rules: []RouteRule{{Type: "domain", Value: "example.org", Action: "direct"}}}}
	if err := s.validateProcessRouteGuard(req); err != nil {
		t.Fatal(err)
	}
	req.RequireLinuxTunUDPLease = true
	if s.validateProcessRouteGuard(req) == nil {
		t.Fatal("explicit requirement ignored")
	}
	req.RequireLinuxTunUDPLease = false
	req.Settings.Rules = append(req.Settings.Rules, RouteRule{Type: "process", Value: "example"})
	for _, action := range []string{"direct", "proxy", "block"} {
		req.Settings.Rules[1].Action = action
		if s.validateProcessRouteGuard(req) == nil {
			t.Fatalf("legacy %s process rule accepted", action)
		}
	}
	req.Settings.RouteMode = "global"
	if err := s.validateProcessRouteGuard(req); err != nil {
		t.Fatal(err)
	}
	req.Settings.RouteMode = "rules"
	req.Settings.Mode = "proxy"
	if err := s.validateProcessRouteGuard(req); err != nil {
		t.Fatal(err)
	}
	s.linuxTunUDPLease = true
	req.RequireLinuxTunUDPLease = true
	if s.validateProcessRouteGuard(req) == nil {
		t.Fatal("proxy accepted TUN requirement")
	}
}

func TestLinuxTunUDPLeaseJSON(t *testing.T) {
	for _, raw := range []string{"null", "1", `"true"`, `true,"requireLinuxTunUdpLease":false`} {
		var req ConnectRequest
		if json.Unmarshal([]byte(`{"requireLinuxTunUdpLease":`+raw+"}"), &req) == nil {
			t.Fatal("accepted invalid requirement")
		}
	}
	var req ConnectRequest
	if err := json.Unmarshal([]byte(`{"requireLinuxTunUdpLease":true}`), &req); err != nil || !req.RequireLinuxTunUDPLease {
		t.Fatal("missing requirement", err)
	}
}
