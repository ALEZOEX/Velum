package main

import "testing"

func TestSelectedLinuxProcessPath(t *testing.T) {
	s := &service{tun: true, linuxTunUDPLease: true}
	req := selectedRequest()
	for _, path := range []string{"/proc/self/exe", "/dev/fd/3", "/sys/kernel/game", "/proc", "/dev", "/sys"} {
		req.Settings.Rules[1].Value = path
		if s.validateProcessRouteGuard(req) == nil {
			t.Errorf("accepted reserved path %q", path)
		}
	}
	for _, path := range []string{"/process/game", "/development/game", "/system/game"} {
		req.Settings.Rules[1].Value = path
		if err := s.validateProcessRouteGuard(req); err != nil {
			t.Errorf("rejected %q: %v", path, err)
		}
	}
}
