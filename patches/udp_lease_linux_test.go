//go:build linux && !android

package process

import (
	"context"
	"net/netip"
	"os"
	"path/filepath"
	"testing"
)

func TestVelumUDPLease(t *testing.T) {
	dir := t.TempDir()
	l := udpLease{filepath.Join(dir, "7"), "socket:[91]", filepath.Join(dir, "exe"), "/opt/game"}
	link := func(name, target string) {
		t.Helper()
		if err := os.Remove(name); err != nil && !os.IsNotExist(err) {
			t.Fatal(err)
		}
		if target != "" {
			if err := os.Symlink(target, name); err != nil {
				t.Fatal(err)
			}
		}
	}
	for _, tc := range []struct {
		fd, exe string
		want    bool
	}{
		{l.socket, l.path, true},
		{"", l.path, false},
		{"socket:[92]", l.path, false},
		{l.socket, "", false},
		{l.socket, "/opt/game2", false},
	} {
		link(l.fd, tc.fd)
		link(l.exe, tc.exe)
		if l.valid() != tc.want {
			t.Errorf("unexpected lease for %q %q", tc.fd, tc.exe)
		}
	}
}

func TestVelumUDPUnknownSnapshot(t *testing.T) {
	ctx := context.Background()
	if UDPProcessInfo(ctx) != nil {
		t.Fatal("ordinary path has a lease")
	}
	ctx, valid := LeaseUDP(ctx, netip.AddrPort{}, netip.AddrPort{})
	info := UDPProcessInfo(ctx)
	if valid != nil || info == nil || info.ProcessPath != "" || info.UserId != -1 {
		t.Fatal("unknown owner must be explicit and non-reusable")
	}
}
