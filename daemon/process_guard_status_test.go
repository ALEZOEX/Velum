package main

import (
	"encoding/json"
	"runtime"
	"runtime/debug"
	"strings"
	"testing"
)

func TestWindowsProcessOwnerVersion(t *testing.T) {
	const header = "sing-box version 1.12.12\n\nEnvironment: go1.24.0 windows/amd64\n"
	const desktop = "Tags: with_utls,with_quic,with_clash_api,with_gvisor,with_wireguard"
	const release = desktop + ",velum_process_owner_v2\n"
	const end = "CGO: disabled\n"
	for _, tc := range []struct {
		name, output string
		want         bool
	}{
		{"release", header + release + end, true},
		{"revision", header + "Tags: velum_process_owner_v2,with_gvisor\nRevision: abcd\nCGO: enabled\n", true},
		{"missing gVisor", header + "Tags: velum_process_owner_v2\n" + end, false},
		{"wrong gVisor tag", header + "Tags: no_with_gvisor,velum_process_owner_v2\n" + end, false},
		{"duplicate gVisor", header + "Tags: with_gvisor,with_gvisor,velum_process_owner_v2\n" + end, false},
		{"v1", header + desktop + ",velum_process_owner_v1\n" + end, false},
		{"mixed v1", header + "Tags: velum_process_owner_v1,velum_process_owner_v2\n" + end, false},
		{"duplicate owner", header + "Tags: velum_process_owner_v2,velum_process_owner_v2\n" + end, false},
		{"stock", header + end, false},
		{"desktop and WFP lab", header + desktop + "\n" + end, false},
		{"owner lab", header + desktop + ",velum_owner_lab\n" + end, false},
		{"mixed owner lab", header + desktop + ",velum_owner_lab,velum_process_owner_v2\n" + end, false},
		{"mixed WFP lab", header + "Tags: velum_process_owner_v2,wfp_lab\n" + end, false},
		{"virtual lab", header + "Tags: wfp_virtual_lab,velum_process_owner_v2\n" + end, false},
		{"suffix", header + desktop + ",velum_process_owner_v20\n" + end, false},
		{"prefix", header + desktop + ",no_velum_process_owner_v2\n" + end, false},
		{"revision only", header + desktop + "\nRevision: velum_process_owner_v2\n" + end, false},
		{"duplicate tags line", header + release + desktop + "\n" + end, false},
		{"truncated", header + release, false},
		{"other OS", strings.Replace(header, "windows", "linux", 1) + release + end, false},
		{"other version", strings.Replace(header, "1.12.12", "1.12.13", 1) + release + end, false},
	} {
		t.Run(tc.name, func(t *testing.T) {
			if got := hasWindowsProcessOwner(tc.output, ownerBuildInfo()); got != tc.want {
				t.Fatalf("hasWindowsProcessOwner = %v, want %v", got, tc.want)
			}
		})
	}
}

func ownerBuildInfo() *debug.BuildInfo {
	return &debug.BuildInfo{Path: "github.com/sagernet/sing-box/cmd/sing-box", Deps: []*debug.Module{{
		Path: "github.com/sagernet/sing", Version: "v0.7.13",
		Replace: &debug.Module{Path: "./velum-win-owner2", Version: "(devel)"},
	}}}
}

func TestWindowsProcessOwnerRequiresBuildInfo(t *testing.T) {
	const version = coreVersionLine + "\nEnvironment: go1.24.0 windows/amd64\nTags: with_gvisor,velum_process_owner_v2\nCGO: disabled\n"
	if hasWindowsProcessOwner(version, nil) {
		t.Fatal("accepted tag with no build metadata")
	}
	for name, change := range map[string]func(*debug.BuildInfo){
		"wrong command":             func(i *debug.BuildInfo) { i.Path += "-test" },
		"wrong dependency":          func(i *debug.BuildInfo) { i.Deps[0].Path += "-test" },
		"wrong version":             func(i *debug.BuildInfo) { i.Deps[0].Version = "v0.7.12" },
		"stock":                     func(i *debug.BuildInfo) { i.Deps[0].Replace = nil },
		"wrong patch":               func(i *debug.BuildInfo) { i.Deps[0].Replace.Path = "./velum-sing-udp2" },
		"wrong replacement version": func(i *debug.BuildInfo) { i.Deps[0].Replace.Version = "v0.7.13" },
	} {
		info := ownerBuildInfo()
		change(info)
		if hasWindowsProcessOwner(version, info) {
			t.Errorf("accepted %s", name)
		}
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
			var ownerVersion float64
			if allowed && owner {
				ownerVersion = 2
			}
			if got := s.windowsTunOwnerVersion("windows"); float64(got) != ownerVersion {
				t.Errorf("Windows owner version = %v, want %v", got, ownerVersion)
			}
			if runtime.GOOS != "windows" {
				ownerVersion = 0
			}
			if view["windowsTunOwnerVersion"] != ownerVersion {
				t.Errorf("owner version = %v, want %v", view["windowsTunOwnerVersion"], ownerVersion)
			}
			if view["processRouteGuard"] != want {
				t.Errorf("tunAllowed=%v windowsProcessOwner=%v processRouteGuard=%v", allowed, owner, view["processRouteGuard"])
			}
		}
	}
}
