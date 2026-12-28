//go:build linux && !android

package process

import (
	"context"
	"net"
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
	ctx, valid := LeaseUDP(ctx, UDPSocketID(ctx, netip.AddrPort{}, netip.AddrPort{}))
	info := UDPProcessInfo(ctx)
	if valid != nil || info == nil || info.ProcessPath != "" || info.UserId != -1 {
		t.Fatal("unknown owner must be explicit and non-reusable")
	}
}

// Exec the test binary as PID 1 in fresh PID and network namespaces with
// private /proc and only lo up. No listener at the destination is needed.
func BenchmarkVelumUDPLease(b *testing.B) {
	if os.Getpid() != 1 {
		b.Fatal("exec benchmark as PID 1 in isolated PID and network namespaces")
	}
	ifaces, err := net.Interfaces()
	if err != nil || len(ifaces) != 1 || ifaces[0].Flags&net.FlagLoopback == 0 {
		b.Fatalf("expected isolated loopback only, got %v (%v)", ifaces, err)
	}
	for _, network := range []string{"udp4", "udp6"} {
		b.Run(network, func(b *testing.B) {
			addr := netip.MustParseAddr("127.0.0.1")
			if network == "udp6" {
				addr = netip.IPv6Loopback()
			}
			peer := netip.AddrPortFrom(addr, 443)
			conn, err := net.DialUDP(network, nil, net.UDPAddrFromAddrPort(peer))
			if err != nil {
				b.Fatal(err)
			}
			defer conn.Close()
			src := conn.LocalAddr().(*net.UDPAddr).AddrPort()
			ctx := context.Background()
			inode, uid, err := findSocketOwner(ctx, "udp", src, peer)
			if err != nil || inode == 0 || uid != uint32(os.Getuid()) {
				b.Fatalf("unexpected owner inode=%d uid=%d err=%v", inode, uid, err)
			}
			owner := UDPSocketID(ctx, src, peer)
			snapshot, valid := LeaseUDP(ctx, owner)
			exe, err := os.Readlink("/proc/self/exe")
			if err != nil || valid == nil || !valid() || UDPProcessInfo(snapshot).ProcessPath != exe {
				b.Fatalf("cannot verify benchmark socket and executable (%v)", err)
			}

			b.Run("ReadlinkFDExe", func(b *testing.B) {
				b.ReportAllocs()
				for i := 0; i < b.N; i++ {
					if !valid() {
						b.Fatal("lease expired")
					}
				}
			})
			b.Run("FindSocketOwner", func(b *testing.B) {
				b.ReportAllocs()
				for i := 0; i < b.N; i++ {
					got, user, err := findSocketOwner(ctx, "udp", src, peer)
					if err != nil || got != inode || user != uid {
						b.Fatalf("owner changed inode=%d uid=%d err=%v", got, user, err)
					}
				}
			})
			b.Run("LeaseUDP", func(b *testing.B) {
				b.ReportAllocs()
				for i := 0; i < b.N; i++ {
					next, check := LeaseUDP(ctx, UDPSocketID(ctx, src, peer))
					if check == nil || UDPProcessInfo(next).ProcessPath != exe {
						b.Fatal("lost socket owner")
					}
				}
			})
		})
	}
}
