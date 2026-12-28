//go:build windows

package process

import (
	"net/netip"
	"testing"

	"github.com/sagernet/sing/common/winiphlpapi"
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

func TestVelumWindowsOwnerCountOnlyTable(t *testing.T) {
	rows, err := readSocketTable(func() ([]winiphlpapi.MibUdpRowOwnerPid, error) {
		data := make([]byte, 4)
		_ = data[4]
		return nil, nil
	})
	if rows != nil || err != ErrNotFound {
		t.Fatalf("count-only table returned %v, error %v", rows, err)
	}
}
