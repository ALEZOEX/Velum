//go:build linux && !android

package process

import (
	"context"
	"fmt"
	"net"
	"net/netip"
	"os"
	"path/filepath"
	"syscall"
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

func requireIsolatedLoopback(b *testing.B) {
	b.Helper()
	if os.Getpid() != 1 {
		b.Fatal("exec benchmark as PID 1 in isolated PID and network namespaces")
	}
	ifaces, err := net.Interfaces()
	if err != nil || len(ifaces) != 1 || ifaces[0].Flags&net.FlagLoopback == 0 {
		b.Fatalf("expected isolated loopback only, got %v (%v)", ifaces, err)
	}
}

// Keep both families populated: IPv4 lookups also check dual-stack IPv6
// owners. Rotate unconnected sources and verify against the open FDs,
// independently of inet_diag. No packets are sent.
func BenchmarkVelumUDPTable(b *testing.B) {
	requireIsolatedLoopback(b)
	type source struct {
		addr  netip.AddrPort
		inode uint32
	}
	ctx := context.Background()
	uid := uint32(os.Getuid())
	for _, count := range []int{1, 128, 1024} {
		b.Run(fmt.Sprintf("perFamily=%d", count), func(b *testing.B) {
			var sources [2][]source
			networks := []string{"udp4", "udp6"}
			for family, network := range networks {
				ip := net.IPv4(127, 0, 0, 1)
				if network == "udp6" {
					ip = net.IPv6loopback
				}
				for i := 0; i < count; i++ {
					conn, err := net.ListenUDP(network, &net.UDPAddr{IP: ip})
					if err != nil {
						b.Fatalf("%s socket %d: %v", network, i, err)
					}
					defer conn.Close()
					raw, err := conn.SyscallConn()
					if err != nil {
						b.Fatal(err)
					}
					var stat syscall.Stat_t
					var statErr error
					err = raw.Control(func(fd uintptr) { statErr = syscall.Fstat(int(fd), &stat) })
					if err != nil || statErr != nil || stat.Ino == 0 || uint64(uint32(stat.Ino)) != stat.Ino {
						b.Fatalf("socket inode=%d control=%v fstat=%v", stat.Ino, err, statErr)
					}
					addr := conn.LocalAddr().(*net.UDPAddr).AddrPort()
					sources[family] = append(sources[family], source{addr, uint32(stat.Ino)})
				}
			}
			for family, network := range networks {
				sockets := sources[family]
				peer := netip.AddrPortFrom(sockets[0].addr.Addr(), 443)
				b.Run(network, func(b *testing.B) {
					b.ReportAllocs()
					for i := 0; i < b.N; i++ {
						want := sockets[i%count]
						inode, user, err := findSocketOwner(ctx, "udp", want.addr, peer)
						if err != nil || inode != want.inode || user != uid {
							b.Fatalf("%v: inode=%d uid=%d err=%v, want inode=%d uid=%d", want.addr, inode, user, err, want.inode, uid)
						}
					}
				})
			}
		})
	}
}

// Exec the test binary as PID 1 in fresh PID and network namespaces with
// private /proc and only lo up. No listener at the destination is needed.
func BenchmarkVelumUDPLease(b *testing.B) {
	requireIsolatedLoopback(b)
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
