package main

import (
	"bytes"
	"context"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"runtime"
	"strings"
	"testing"
	"time"
)

func selectedRequest() ConnectRequest {
	process := "/opt/private-game/My Game.ExE"
	if runtime.GOOS == "windows" {
		process = "private-game.ExE"
	}
	return ConnectRequest{
		URI: "private-profile", ProfileSource: "aabbccddeeff1234", RequireProcessRouteGuard: true,
		Settings: ConnectionSettings{Mode: "tun", RouteMode: "rules", Rules: []RouteRule{
			{Action: "block", Type: "domain", Value: "private-block.test"},
			{Action: "proxy", Type: "process", Value: process},
			{Action: "direct", Type: "protocol", Value: "tcp"},
			{Action: "direct", Type: "protocol", Value: "udp"},
		}},
	}
}

func TestSelectedRequestValidation(t *testing.T) {
	s := &service{tun: true, windowsProcessOwner: true, linuxTunUDPLease: runtime.GOOS == "linux"}
	req := selectedRequest()
	if runtime.GOOS != "linux" && runtime.GOOS != "windows" {
		if s.validateProcessRouteGuard(req) == nil {
			t.Fatal("accepted unsupported platform")
		}
		return
	}
	if err := s.validateProcessRouteGuard(req); err != nil {
		t.Fatal(err)
	}
	req.Settings.Mode = ""
	req.Settings.Rules = req.Settings.Rules[1:]
	if err := s.validateProcessRouteGuard(req); err != nil {
		t.Fatal(err)
	}
	for name, change := range map[string]func(*ConnectRequest){
		"proxy mode":      func(r *ConnectRequest) { r.Settings.Mode = "proxy" },
		"local":           func(r *ConnectRequest) { r.ProfileSource = "local" },
		"legacy":          func(r *ConnectRequest) { r.ProfileSource = "" },
		"global":          func(r *ConnectRequest) { r.Settings.RouteMode = "global" },
		"exclusions":      func(r *ConnectRequest) { r.Exclusions = []string{"private.test"} },
		"no process":      func(r *ConnectRequest) { r.Settings.Rules = r.Settings.Rules[2:] },
		"only blocks":     func(r *ConnectRequest) { r.Settings.Rules[1] = r.Settings.Rules[0] },
		"misordered":      func(r *ConnectRequest) { rules := r.Settings.Rules; rules[0], rules[1] = rules[1], rules[0] },
		"provider direct": func(r *ConnectRequest) { r.Settings.Rules[0].Action = "direct" },
		"process direct":  func(r *ConnectRequest) { r.Settings.Rules[1].Action = "direct" },
		"invalid process": func(r *ConnectRequest) { r.Settings.Rules[1].Value = "relative/game.exe" },
		"no udp":          func(r *ConnectRequest) { r.Settings.Rules = r.Settings.Rules[:3] },
		"no tcp":          func(r *ConnectRequest) { r.Settings.Rules[2].Value = "udp" },
		"wrong action":    func(r *ConnectRequest) { r.Settings.Rules[3].Action = "proxy" },
	} {
		t.Run(name, func(t *testing.T) {
			req := selectedRequest()
			change(&req)
			if s.validateProcessRouteGuard(req) == nil {
				t.Fatal("accepted invalid selected-app request")
			}
		})
	}
}

func TestSelectedRequestJSON(t *testing.T) {
	for _, raw := range []string{"{}", `{"requireProcessRouteGuard":false}`} {
		var req ConnectRequest
		if err := json.Unmarshal([]byte(raw), &req); err != nil || req.RequireProcessRouteGuard || (&service{}).validateProcessRouteGuard(req) != nil {
			t.Fatal("legacy request rejected")
		}
	}
	for _, raw := range []string{"null", "1", `"true"`, `true,"requireProcessRouteGuard":false`} {
		var req ConnectRequest
		if json.Unmarshal([]byte(`{"requireProcessRouteGuard":`+raw+"}"), &req) == nil {
			t.Fatal("accepted invalid guard flag")
		}
	}
}

func TestSelectedRequestRejectedBeforeControl(t *testing.T) {
	for _, tc := range []struct {
		name          string
		tun, owner    bool
		udp, legacy   bool
		windowsAction string
	}{
		{name: "no TUN", owner: true},
		{name: "invalid fallback", tun: true, owner: true},
		{name: "no Windows owner", tun: true},
		{name: "Windows manual old client", tun: true, windowsAction: "block", legacy: true},
		{name: "Windows subscription old client", tun: true, windowsAction: "direct", legacy: true},
		{name: "Windows explicit owner", tun: true, windowsAction: "proxy"},
		{name: "old Linux core", tun: true, owner: true, udp: true},
		{name: "old Linux core and client", tun: true, owner: true, udp: true, legacy: true},
	} {
		t.Run(tc.name, func(t *testing.T) {
			if tc.tun && !tc.owner && runtime.GOOS != "windows" {
				t.Skip("Windows owner capability")
			}
			req := selectedRequest()
			want := "Выбранные"
			if tc.windowsAction != "" {
				want = "Windows TUN"
				req.RequireProcessRouteGuard = false
				req.Settings.Rules = req.Settings.Rules[1:2]
				req.Settings.Rules[0].Action = tc.windowsAction
				if tc.windowsAction == "block" {
					req.ProfileSource = "local"
					req.Settings.Mode = ""
				}
				if !tc.legacy {
					req.RequireWindowsTunOwnerVersion = 2
				}
			} else if tc.udp {
				if runtime.GOOS != "linux" {
					t.Skip("Linux TUN only")
				}
				want = "Обновите службу Velum и ядро sing-box"
				req.RequireLinuxTunUDPLease = processGuardRequirement(!tc.legacy)
				if !tc.legacy {
					req.RequireLinuxTunUDPLeaseVersion = 2
				} else {
					req.RequireProcessRouteGuard = false
					req.Settings.Mode = ""
				}
			} else if !tc.tun {
				req.Settings.Mode = ""
			} else if tc.owner {
				req.Settings.Rules[3].Value = "tcp"
			}
			body, err := json.Marshal(req)
			if err != nil {
				t.Fatal(err)
			}
			retry := time.Now()
			old := &ConnectRequest{URI: "old"}
			ctx, cancel := context.WithCancel(context.Background())
			defer cancel()
			s := &service{state: "running", token: "test", tun: tc.tun, windowsProcessOwner: tc.owner, desired: old,
				controlGeneration: 7, controlCancel: cancel, reconnectAt: retry, activeProfile: "old", lastError: "old warning"}
			for _, path := range []string{"/v1/connect", "/v1/connect", "/v1/reconnect"} {
				if path == "/v1/reconnect" {
					s.desired = &req
				}
				before := s.desired
				r := httptest.NewRequest(http.MethodPost, path, bytes.NewReader(body))
				r.Header.Set("Authorization", "Bearer test")
				w := httptest.NewRecorder()
				s.handler(w, r)
				if w.Code != http.StatusBadRequest || !strings.Contains(w.Body.String(), want) || strings.Contains(w.Body.String(), "private-") {
					t.Fatalf("unexpected guard response, status %d", w.Code)
				}
				if ctx.Err() != nil || s.controlGeneration != 7 || s.starting || s.state != "running" || s.activeProfile != "old" ||
					s.desired != before || s.reconnectAt != retry || s.lastError != "old warning" || len(s.logs.entries()) != 0 {
					t.Fatal("rejection disturbed prior session or wrote logs")
				}
			}
			s.controlCancel = nil
			s.state = "error"
			s.automaticReconnect(context.Background(), 7, *s.desired, 1)
			if s.controlGeneration != 7 || !s.reconnectAt.IsZero() || s.desired != &req || !strings.Contains(s.lastError, want) || strings.Contains(s.lastError, "private-") || len(s.logs.entries()) != 0 {
				t.Fatal("automatic retry bypassed guard")
			}
			if err := s.connectRequest(req); err == nil || !strings.Contains(err.Error(), want) {
				t.Fatal("direct start bypassed guard")
			}
		})
	}
}

func TestSelectedRequestWindowsOwner(t *testing.T) {
	s := &service{tun: true}
	if s.processRouteGuard("windows") {
		t.Fatal("advertised Windows TUN without process owner support")
	}
	s.windowsProcessOwner = true
	if !s.processRouteGuard("windows") || s.processRouteGuard("darwin") {
		t.Fatal("guard capability does not match platform")
	}
	if !selectedProcess("My Game.ExE", "windows") || selectedProcess(`C:\Games\game.exe`, "windows") || selectedProcess(":System", "windows") {
		t.Fatal("expected a Windows executable name")
	}
}

func TestWindowsTunOwnerRequirementJSON(t *testing.T) {
	for _, raw := range []string{"null", "false", "true", "0", "1", "3", "2.0", "2e0", `"2"`, `2,"requireWindowsTunOwnerVersion":2`} {
		var req ConnectRequest
		if json.Unmarshal([]byte(`{"requireWindowsTunOwnerVersion":`+raw+"}"), &req) == nil {
			t.Errorf("accepted %s", raw)
		}
	}
	var req ConnectRequest
	if err := json.Unmarshal([]byte(`{"requireWindowsTunOwnerVersion":2}`), &req); err != nil || req.RequireWindowsTunOwnerVersion != 2 {
		t.Fatal("missing requirement", err)
	}
	s := &service{tun: true, windowsProcessOwner: true, linuxTunUDPLease: true}
	if err := s.validateProcessRouteGuard(req); (err == nil) != (runtime.GOOS == "windows") {
		t.Fatalf("unexpected admission on %s: %v", runtime.GOOS, err)
	}
	req.Settings.Mode = "proxy"
	if s.validateProcessRouteGuard(req) == nil {
		t.Fatal("proxy accepted TUN requirement")
	}
}
