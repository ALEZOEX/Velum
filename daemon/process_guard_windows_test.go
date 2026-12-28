package main

import "testing"

func TestWindowsTunOwnerScope(t *testing.T) {
	s := &service{tun: true}
	req := ConnectRequest{Settings: ConnectionSettings{RouteMode: "rules", Rules: []RouteRule{{Type: "domain", Value: "example.org", Action: "direct"}}}}
	if err := s.validateProcessRouteGuard(req); err != nil {
		t.Fatal(err)
	}
	req.Settings.Rules[0] = RouteRule{Type: "process", Value: "game.exe", Action: "direct"}
	req.Settings.RouteMode = "global"
	if err := s.validateProcessRouteGuard(req); err != nil {
		t.Fatal(err)
	}
	req.Settings.RouteMode = "rules"
	req.Settings.Mode = "proxy"
	if err := s.validateProcessRouteGuard(req); err != nil {
		t.Fatal(err)
	}
	req.Settings.Mode = "tun"
	s.windowsProcessOwner = true
	for _, version := range []windowsOwnerVersion{0, 2} {
		req.RequireWindowsTunOwnerVersion = version
		if err := s.validateProcessRouteGuard(req); err != nil {
			t.Fatal(err)
		}
	}
	s.tun = false
	req.Settings.Mode = ""
	if s.validateProcessRouteGuard(req) == nil {
		t.Fatal("proxy-only service accepted TUN requirement")
	}
}
