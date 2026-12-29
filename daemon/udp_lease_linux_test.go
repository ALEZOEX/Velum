package main

import (
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"runtime/debug"
	"strings"
	"testing"
)

func TestLinuxTunUDPLeaseStatus(t *testing.T) {
	const core = "github.com/sagernet/sing-box/cmd/sing-box"
	const sing = "github.com/sagernet/sing"
	const version = "v0.7.13"
	local := &debug.Module{Path: "./velum-sing-udp2", Version: "(devel)"}
	for _, tc := range []struct {
		name, path, dep, version string
		replace                  *debug.Module
		tun, want                bool
	}{
		{"legacy", core, sing, version, &debug.Module{Path: "./velum-sing", Version: "(devel)"}, true, false},
		{"patched", core, sing, version, local, true, true},
		{"proxy only", core, sing, version, local, false, false},
		{"stock", core, sing, version, nil, true, false},
		{"wrong command", core + "-test", sing, version, local, true, false},
		{"wrong dependency", core, sing + "-tun", version, local, true, false},
		{"wrong version", core, sing, "v0.7.12", local, true, false},
		{"wrong fork", core, sing, version, &debug.Module{Path: "./other", Version: "(devel)"}, true, false},
		{"wrong replacement version", core, sing, version, &debug.Module{Path: "./velum-sing-udp2", Version: version}, true, false},
	} {
		t.Run(tc.name, func(t *testing.T) {
			info := &debug.BuildInfo{Path: tc.path, Deps: []*debug.Module{{Path: tc.dep, Version: tc.version, Replace: tc.replace}}}
			s := &service{token: "test", tun: tc.tun, linuxTunUDPLease: hasLinuxTunUDPLease(info), state: "disconnected"}
			r := httptest.NewRequest(http.MethodGet, "/v1/status", nil)
			r.Header.Set("Authorization", "Bearer test")
			w := httptest.NewRecorder()
			s.handler(w, r)
			var view map[string]any
			wantVersion := float64(0)
			if tc.want {
				wantVersion = 2
			}
			if w.Code != http.StatusOK || json.Unmarshal(w.Body.Bytes(), &view) != nil || view["linuxTunUdpLease"] != tc.want || view["linuxTunUdpLeaseVersion"] != wantVersion {
				t.Fatalf("status %d lease %v, want %v", w.Code, view["linuxTunUdpLease"], tc.want)
			}
			req := selectedRequest()
			req.RequireLinuxTunUDPLeaseVersion = 2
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

func TestInstalledProcessOwnerRequirement(t *testing.T) {
	module := &debug.Module{Path: "github.com/sagernet/sing", Version: "v0.7.13"}
	info := &debug.BuildInfo{Path: "github.com/sagernet/sing-box/cmd/sing-box", Deps: []*debug.Module{module}}
	for _, path := range []string{"./velum-sing-udp2", "./velum-sing-udp2-owner1", "./velum-sing-udp2-owner10", "./velum-win-owner2"} {
		module.Replace = &debug.Module{Path: path, Version: "(devel)"}
		want := path == "./velum-sing-udp2-owner1"
		if hasLinuxOwnerClient(info) != want || hasLinuxTunUDPLease(info) != (want || path == "./velum-sing-udp2") {
			t.Errorf("bad Linux owner metadata: %s", path)
		}
	}
	for _, id := range []string{"", "x", "0", "0100", "1000"} {
		t.Setenv("VELUM_OWNER_UID", id)
		uid := linuxOwnerUID()
		if (uid == 1000) != (id == "1000") {
			t.Fatal(id, uid)
		}
		s := &service{token: "test", serviceMode: "systemd", tun: true, linuxTunUDPLease: true, linuxOwnerUID: uid, state: "disconnected"}
		if err := s.validateProcessRouteGuard(ConnectRequest{Settings: ConnectionSettings{Mode: "tun"}}); err != nil {
			t.Fatal("ordinary TUN should not require process lookup", err)
		}
		if err := s.validateProcessRouteGuard(selectedRequest()); (err == nil) != (uid == 1000) {
			t.Fatalf("unexpected owner guard, uid=%d: %v", uid, err)
		}
		r := httptest.NewRequest(http.MethodGet, "/v1/status", nil)
		r.Header.Set("Authorization", "Bearer test")
		w := httptest.NewRecorder()
		s.handler(w, r)
		var view map[string]any
		if w.Code != http.StatusOK || json.Unmarshal(w.Body.Bytes(), &view) != nil ||
			(view["linuxServiceOwnerVersion"] == float64(1)) != (uid == 1000) ||
			(view["linuxTunUdpLeaseVersion"] == float64(2)) != (uid == 1000) {
			t.Fatalf("incorrect process support for %d", uid)
		}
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

func TestLinuxTunUDPLeaseVersionJSON(t *testing.T) {
	for _, raw := range []string{"null", "true", "0", "1", "3", "2.0", `"2"`, `2,"requireLinuxTunUdpLeaseVersion":2`} {
		var req ConnectRequest
		if json.Unmarshal([]byte(`{"requireLinuxTunUdpLeaseVersion":`+raw+"}"), &req) == nil {
			t.Fatalf("accepted version %s", raw)
		}
	}
	const body = `{"requireLinuxTunUdpLease":true,"requireLinuxTunUdpLeaseVersion":2}`
	decode := func(target any) error {
		r := httptest.NewRequest(http.MethodPost, "/v1/connect", strings.NewReader(body))
		return decodeBody(httptest.NewRecorder(), r, target)
	}
	var legacy struct {
		RequireLinuxTunUDPLease processGuardRequirement `json:"requireLinuxTunUdpLease"`
	}
	if decode(&legacy) == nil {
		t.Fatal("strict legacy decoder accepted v2")
	}
	var req ConnectRequest
	if decode(&req) != nil || !req.RequireLinuxTunUDPLease || req.RequireLinuxTunUDPLeaseVersion != 2 {
		t.Fatal("v2 requirement lost")
	}
}
