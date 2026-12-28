package process

import (
	"net/netip"
	"testing"
)

func TestVelumWindowsOwnerTCPExactTuple(t *testing.T) {
	parse := netip.MustParseAddrPort
	for _, tc := range []struct {
		name                               string
		source, destination, local, remote string
	}{
		{"IPv4", "192.0.2.1:50000", "198.51.100.1:443", "192.0.2.1:50000", "198.51.100.1:443"},
		{"IPv6", "[2001:db8::1]:50000", "[2001:db8::2]:443", "[2001:db8::1]:50000", "[2001:db8::2]:443"},
		{"mapped", "[::ffff:192.0.2.1]:50000", "[::ffff:198.51.100.1]:443", "192.0.2.1:50000", "198.51.100.1:443"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			src, dst := parse(tc.source), parse(tc.destination)
			local, remote := parse(tc.local), parse(tc.remote)
			otherLocal := local.Addr().Next()
			otherRemote := remote.Addr().Next()
			rows := []socketRow{
				{local: netip.AddrPortFrom(otherLocal, local.Port()), remote: remote, pid: 101},
				{local: netip.AddrPortFrom(local.Addr(), 50001), remote: remote, pid: 102},
				{local: local, remote: netip.AddrPortFrom(otherRemote, remote.Port()), pid: 103},
				{local: local, remote: netip.AddrPortFrom(remote.Addr(), 8443), pid: 104},
				{local: remote, remote: local, pid: 105},
			}
			if pid, err := matchSocketPID("tcp", src, dst, rows); err == nil {
				t.Fatalf("unrelated connection matched PID %d", pid)
			}
			rows = append(rows, socketRow{local: local, remote: remote, pid: 106})
			if pid, err := matchSocketPID("tcp", src, dst, rows); err != nil || pid != 106 {
				t.Fatalf("got PID %d, error %v, want PID 106", pid, err)
			}
			rows = append(rows, socketRow{local: local, remote: remote, pid: 107})
			if pid, err := matchSocketPID("tcp", src, dst, rows); err == nil {
				t.Fatalf("ambiguous connection matched PID %d", pid)
			}
		})
	}
}

func TestVelumWindowsOwnerTCPReservedPID(t *testing.T) {
	src := netip.MustParseAddrPort("192.0.2.1:50000")
	dst := netip.MustParseAddrPort("198.51.100.1:443")
	for _, pid := range []uint32{0, 4} {
		rows := []socketRow{{local: src, remote: dst, pid: pid}}
		if _, err := matchSocketPID("tcp", src, dst, rows); err == nil {
			t.Errorf("accepted reserved PID %d", pid)
		}
	}
}

func TestVelumWindowsOwnerTCPMappedScope(t *testing.T) {
	parse := netip.MustParseAddrPort
	src, dst := parse("192.0.2.1:50000"), parse("198.51.100.1:443")
	scoped := parse("[::ffff:198.51.100.1%7]:443")
	for _, pair := range [][2]netip.AddrPort{{dst, scoped}, {scoped, dst}} {
		rows := []socketRow{{local: src, remote: pair[1], pid: 101}}
		if pid, err := matchSocketPID("tcp", src, pair[0], rows); err == nil || pid != 0 {
			t.Errorf("scoped mapped peer %v returned PID %d, error %v", pair, pid, err)
		}
	}
}
