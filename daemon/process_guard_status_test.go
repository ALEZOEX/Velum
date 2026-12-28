package main

import (
	"encoding/json"
	"runtime"
	"testing"
)

func TestProcessRouteGuardStatus(t *testing.T) {
	for _, allowed := range []bool{false, true} {
		s := &service{tun: allowed, state: "stopped"}
		s.ensureStatusCache()
		var view map[string]any
		if err := json.Unmarshal(s.cachedStatus(), &view); err != nil {
			t.Fatal(err)
		}
		want := allowed && runtime.GOOS == "linux"
		if view["processRouteGuard"] != want {
			t.Errorf("tunAllowed=%v processRouteGuard=%v", allowed, view["processRouteGuard"])
		}
	}
}
