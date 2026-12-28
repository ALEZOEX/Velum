//go:build windows

package process

import (
	"context"
	"net/netip"
	"testing"

	"github.com/sagernet/sing/common/winiphlpapi"
	"golang.org/x/sys/windows"
)

func TestVelumWindowsOwnerTable(t *testing.T) {
	parse := netip.MustParseAddrPort
	// MIB addresses and ports are network-order bytes in little-endian Windows memory.
	tcp4 := winiphlpapi.MibTcpRowOwnerPid{
		DwLocalAddr: 0x010200c0, DwLocalPort: 0x50c3,
		DwRemoteAddr: 0x026433c6, DwRemotePort: 0xbb01,
		DwState: 3, DwOwningPid: 70001,
	}
	tcp6 := winiphlpapi.MibTcp6RowOwnerPid{
		UcLocalAddr: netip.MustParseAddr("fe80::1").As16(), DwLocalScopeId: 0x07000000, DwLocalPort: 0x50c3,
		UcRemoteAddr: netip.MustParseAddr("fe80::2").As16(), DwRemoteScopeId: 0x07000000, DwRemotePort: 0xbb01,
		DwState: 5, DwOwningPid: 70002,
	}
	udp4 := winiphlpapi.MibUdpRowOwnerPid{DwLocalAddr: tcp4.DwLocalAddr, DwLocalPort: 0x3500, DwOwningPid: 70003}
	udp6 := winiphlpapi.MibUdp6RowOwnerPid{UcLocalAddr: tcp6.UcLocalAddr, DwLocalScopeId: 0x07000000, DwLocalPort: 0x3500, DwOwningPid: 70004}
	for _, tc := range []struct {
		name      string
		got, want socketRow
	}{
		{"SYN_SENT", tcp4SocketRow(tcp4), socketRow{local: parse("192.0.2.1:50000"), remote: parse("198.51.100.2:443"), pid: 70001}},
		{"ESTABLISHED", tcp6SocketRow(tcp6), socketRow{local: parse("[fe80::1%7]:50000"), remote: parse("[fe80::2%7]:443"), pid: 70002}},
		{"UDP4", udp4SocketRow(udp4), socketRow{local: parse("192.0.2.1:53"), pid: 70003}},
		{"UDP6", udp6SocketRow(udp6), socketRow{local: parse("[fe80::1%7]:53"), pid: 70004}},
	} {
		if tc.got != tc.want {
			t.Errorf("%s: got %+v, want %+v", tc.name, tc.got, tc.want)
		}
	}

	tcp4.DwState, tcp6.DwState = 11, 11 // TIME_WAIT can outlive the owning process.
	if tcp4SocketRow(tcp4).local.IsValid() || tcp6SocketRow(tcp6).local.IsValid() {
		t.Error("accepted a stale TCP connection")
	}
}

func TestVelumWindowsOwnerScope(t *testing.T) {
	parse := netip.MustParseAddrPort
	src, dst := parse("[fe80::1%7]:50000"), parse("[fe80::2%7]:443")
	row := socketRow{local: src, remote: dst, pid: 101}
	other := socketRow{local: parse("[fe80::1%8]:50000"), remote: parse("[fe80::3%8]:8443"), pid: 102}
	for _, rows := range [][]socketRow{{row}, {row, other}, {other, row}} {
		if pid, err := matchSocketPID("tcp", src, dst, rows); err != nil || pid != 101 {
			t.Errorf("scoped connection with rows %v got PID %d, error %v", rows, pid, err)
		}
	}
	other.remote = dst
	for _, rows := range [][]socketRow{{row, other}, {other, row}} {
		if pid, err := matchSocketPID("tcp", src, dst, rows); err == nil || pid != 0 {
			t.Errorf("conflicting local scopes for the same peer returned PID %d, error %v", pid, err)
		}
	}
	for _, pair := range [][2]netip.AddrPort{
		{parse("[fe80::1]:50000"), dst},
		{parse("[fe80::1%8]:50000"), dst},
		{src, parse("[fe80::2%8]:443")},
	} {
		if pid, err := matchSocketPID("tcp", pair[0], pair[1], []socketRow{row}); err == nil || pid != 0 {
			t.Errorf("wrong scope %v returned PID %d, error %v", pair, pid, err)
		}
	}
}

func TestVelumWindowsOwnerFamilies(t *testing.T) {
	src := netip.MustParseAddrPort("192.0.2.1:50000")
	dst := netip.MustParseAddrPort("198.51.100.2:443")
	for _, network := range []string{"tcp", "udp"} {
		for _, tc := range []struct {
			name         string
			v4, v6, want uint32
			fail         uint32
		}{
			{"empty", 0, 0, 0, 0},
			{"empty IPv6", 101, 0, 101, 0},
			{"mapped only", 0, 102, 102, 0},
			{"same owner", 101, 101, 101, 0},
			{"conflict", 101, 102, 0, 0},
			{"failed IPv4", 0, 102, 0, windows.AF_INET},
			{"failed IPv6", 101, 0, 0, windows.AF_INET6},
		} {
			t.Run(network+"/"+tc.name, func(t *testing.T) {
				read := func(family uint32, buf []uint32, size *uint32) error {
					if family == tc.fail {
						return windows.ERROR_ACCESS_DENIED
					}
					const local, remote = 0x010200c0, 0x026433c6
					pid := tc.v4
					row := []uint32{local, 0x50c3}
					if network == "tcp" {
						row = []uint32{5, local, 0x50c3, remote, 0xbb01}
					}
					if family == windows.AF_INET6 {
						pid = tc.v6
						// ::ffff:192.0.2.1 and ::ffff:198.51.100.2 in Windows DWORDs.
						row = []uint32{0, 0, 0xffff0000, local, 0, 0x50c3}
						if network == "tcp" {
							row = append(row, 0, 0, 0xffff0000, remote, 0, 0xbb01, 5)
						}
					}
					if pid == 0 {
						buf[0] = 0
						return nil
					}
					row = append(row, pid)
					if len(buf) < 1+len(row) {
						*size = uint32(1+len(row)) * 4
						return windows.ERROR_INSUFFICIENT_BUFFER
					}
					buf[0] = 1
					copy(buf[1:], row)
					return nil
				}
				var got uint32
				var err error
				if network == "tcp" {
					got, err = lookupSocketPID(context.Background(), network, src, dst, read, tcp4SocketRow, tcp6SocketRow)
				} else {
					got, err = lookupSocketPID(context.Background(), network, src, dst, read, udp4SocketRow, udp6SocketRow)
				}
				if got != tc.want || (err == nil) != (tc.want != 0) || (tc.fail != 0 && err != windows.ERROR_ACCESS_DENIED) {
					t.Fatalf("got PID %d, error %v, want PID %d", got, err, tc.want)
				}
			})
		}
	}
}

func TestVelumWindowsOwnerTableBounds(t *testing.T) {
	for _, tc := range []struct {
		name        string
		size, count uint32
		status      error
	}{
		{"short header", 3, 0, nil},
		{"outside allocation", 20, 0, nil},
		{"unaligned", 15, 0, nil},
		{"short row", 12, 1, nil},
		{"excess count", 16, 2, nil},
		{"overflow", 16, ^uint32(0), nil},
		{"no growth", 16, 0, windows.ERROR_INSUFFICIENT_BUFFER},
		{"unaligned growth", 17, 0, windows.ERROR_INSUFFICIENT_BUFFER},
		{"too large", maxSocketTableBytes + 4, 0, windows.ERROR_INSUFFICIENT_BUFFER},
	} {
		t.Run(tc.name, func(t *testing.T) {
			read := func(_ uint32, buf []uint32, size *uint32) error {
				if *size == 4 {
					*size = 16
					return windows.ERROR_INSUFFICIENT_BUFFER
				}
				buf[0], *size = tc.count, tc.size
				return tc.status
			}
			rows, err := readSocketTable[winiphlpapi.MibUdpRowOwnerPid](context.Background(), read, windows.AF_INET)
			if rows != nil || err != windows.ERROR_INVALID_DATA {
				t.Fatalf("got rows %v, error %v", rows, err)
			}
		})
	}
}

func TestVelumWindowsOwnerTableRetry(t *testing.T) {
	for _, tc := range []struct {
		name            string
		cancelAt, calls int
		want            error
	}{
		{"cancel before read", 0, 0, context.Canceled},
		{"cancel during growth", 1, 1, context.Canceled},
		{"cancel on success", 3, 3, context.Canceled},
		{"empty after growth", -1, 3, nil},
		{"persistent growth", -2, maxSocketTableCalls, windows.ERROR_INSUFFICIENT_BUFFER},
	} {
		t.Run(tc.name, func(t *testing.T) {
			ctx, cancel := context.WithCancel(context.Background())
			defer cancel()
			if tc.cancelAt == 0 {
				cancel()
			}
			calls := 0
			read := func(_ uint32, buf []uint32, size *uint32) error {
				calls++
				if calls > tc.calls {
					t.Fatal("unexpected retry")
				}
				if calls == tc.cancelAt {
					cancel()
				}
				if calls == 3 && tc.want != windows.ERROR_INSUFFICIENT_BUFFER {
					buf[0], *size = 0, 4
					return nil
				}
				*size += 12
				return windows.ERROR_INSUFFICIENT_BUFFER
			}
			rows, err := readSocketTable[winiphlpapi.MibUdpRowOwnerPid](ctx, read, windows.AF_INET)
			if rows != nil || err != tc.want || calls != tc.calls {
				t.Fatalf("got rows %v, error %v after %d calls", rows, err, calls)
			}
		})
	}
}
