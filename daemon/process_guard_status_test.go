package main

import (
	"encoding/json"
	"runtime"
	"strings"
	"testing"
)

func TestWindowsProcessOwnerVersion(t *testing.T) {
	const header = "sing-box version 1.12.12\n\nEnvironment: go1.24.0 windows/amd64\n"
	const desktop = "Tags: with_utls,with_quic,with_clash_api,with_gvisor,with_wireguard"
	const release = desktop + ",velum_process_owner_v1\n"
	const end = "CGO: disabled\n"
	for _, tc := range []struct {
		name, output string
		want         bool
	}{
		{"release", header + release + end, true},
		{"revision", header + "Tags: velum_process_owner_v1,with_gvisor\nRevision: abcd\nCGO: enabled\n", true},
		{"stock", header + end, false},
		{"desktop and WFP lab", header + desktop + "\n" + end, false},
		{"owner lab", header + desktop + ",velum_owner_lab\n" + end, false},
		{"mixed owner lab", header + desktop + ",velum_owner_lab,velum_process_owner_v1\n" + end, false},
		{"mixed WFP lab", header + "Tags: velum_process_owner_v1,wfp_lab\n" + end, false},
		{"virtual lab", header + "Tags: wfp_virtual_lab,velum_process_owner_v1\n" + end, false},
		{"suffix", header + desktop + ",velum_process_owner_v10\n" + end, false},
		{"prefix", header + desktop + ",no_velum_process_owner_v1\n" + end, false},
		{"revision only", header + desktop + "\nRevision: velum_process_owner_v1\n" + end, false},
		{"duplicate tags line", header + release + desktop + "\n" + end, false},
		{"truncated", header + release, false},
		{"other OS", strings.Replace(header, "windows", "linux", 1) + release + end, false},
		{"other version", strings.Replace(header, "1.12.12", "1.12.13", 1) + release + end, false},
	} {
		t.Run(tc.name, func(t *testing.T) {
			if got := hasWindowsProcessOwner(tc.output); got != tc.want {
				t.Fatalf("hasWindowsProcessOwner = %v, want %v", got, tc.want)
			}
		})
	}
}

func TestProcessRouteGuardStatus(t *testing.T) {
	for _, allowed := range []bool{false, true} {
		for _, owner := range []bool{false, true} {
			s := &service{tun: allowed, windowsProcessOwner: owner, state: "stopped"}
			s.ensureStatusCache()
			var view map[string]any
			if err := json.Unmarshal(s.cachedStatus(), &view); err != nil {
				t.Fatal(err)
			}
			want := allowed && (runtime.GOOS == "linux" || runtime.GOOS == "windows" && owner)
			if view["processRouteGuard"] != want {
				t.Errorf("tunAllowed=%v windowsProcessOwner=%v processRouteGuard=%v", allowed, owner, view["processRouteGuard"])
			}
		}
	}
}
