//go:build windows

package process

import (
	"context"
	"net/netip"
	"os"
	"strings"
	"testing"

	"golang.org/x/sys/windows"
)

func currentUDPOwner(t *testing.T) [2]uint64 {
	t.Helper()
	var created, exited, kernel, user windows.Filetime
	if err := windows.GetProcessTimes(windows.CurrentProcess(), &created, &exited, &kernel, &user); err != nil {
		t.Fatal(err)
	}
	return [2]uint64{uint64(os.Getpid()), uint64(created.HighDateTime)<<32 | uint64(created.LowDateTime)}
}

func TestVelumWindowsOwnerUDPSnapshots(t *testing.T) {
	owner := currentUDPOwner(t)
	src := netip.MustParseAddrPort("192.0.2.1:50000")
	dst := netip.MustParseAddrPort("198.51.100.1:53")
	exact := socketRow{local: src, pid: uint32(owner[0])}
	other := socketRow{local: netip.MustParseAddrPort("[::]:50000"), pid: exact.pid + 1}
	for _, tc := range []struct {
		name     string
		snapshot uint64
		reads    [][]socketRow
		want     [2]uint64
	}{
		{"stable", owner[1] + 1, [][]socketRow{{exact}, {exact}}, owner},
		{"ambiguous first", owner[1] + 1, [][]socketRow{{exact, other}}, [2]uint64{}},
		{"ambiguous second", owner[1] + 1, [][]socketRow{{exact}, {exact, other}}, [2]uint64{}},
		{"changed PID", owner[1] + 1, [][]socketRow{{exact}, {{local: src, pid: other.pid}}}, [2]uint64{}},
		{"disappeared", owner[1] + 1, [][]socketRow{{exact}, nil}, [2]uint64{}},
		{"same tick", owner[1], [][]socketRow{{exact}}, [2]uint64{}},
		{"newer process", owner[1] - 1, [][]socketRow{{exact}}, [2]uint64{}},
	} {
		t.Run(tc.name, func(t *testing.T) {
			n := 0
			got := udpSocketID(context.Background(), tc.snapshot, func() (uint32, error) {
				if n >= len(tc.reads) {
					t.Fatal("unexpected extra table read")
				}
				n++
				return matchSocketPID("udp", src, dst, tc.reads[n-1])
			})
			if got != tc.want || n != len(tc.reads) {
				t.Fatalf("got %v in %d reads, want %v in %d", got, n, tc.want, len(tc.reads))
			}
		})
	}
	ctx, cancel := context.WithCancel(context.Background())
	cancel()
	if got := UDPSocketID(ctx, src, dst); got != [2]uint64{} {
		t.Fatalf("canceled lookup returned %v", got)
	}
}

func TestVelumWindowsOwnerUDPLease(t *testing.T) {
	owner := currentUDPOwner(t)
	exe, err := os.Executable()
	if err != nil {
		t.Fatal(err)
	}
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	if UDPProcessInfo(ctx) != nil {
		t.Fatal("unexpected preexisting process info")
	}
	leased, valid := LeaseUDP(ctx, owner)
	info := UDPProcessInfo(leased)
	if valid == nil || !valid() || info == nil || uint64(info.ProcessID) != owner[0] || info.UserId != -1 || !strings.EqualFold(info.ProcessPath, exe) {
		t.Fatalf("unexpected lease for %q: %+v", exe, info)
	}
	checkUnknown := func(pair [2]uint64) {
		t.Helper()
		unknown, check := LeaseUDP(leased, pair)
		got := UDPProcessInfo(unknown)
		if check != nil || got == nil || *got != (Info{UserId: -1}) {
			t.Fatalf("expected explicit unknown for %v, got %+v", pair, got)
		}
	}
	for _, pair := range [][2]uint64{
		{}, {0, owner[1]}, {4, owner[1]}, {owner[0], 0},
		{owner[0] | 1<<32, owner[1]}, {owner[0], owner[1] ^ 1}, {owner[0], owner[1] ^ (1 << 32)},
	} {
		checkUnknown(pair)
	}
	cancel()
	if valid() {
		t.Fatal("lease survived cancellation")
	}
	checkUnknown(owner)
}

func TestVelumWindowsOwnerUDPClosesHandle(t *testing.T) {
	for _, result := range []bool{false, true} {
		var captured windows.Handle
		ok := withUDPProcess(context.Background(), uint32(os.Getpid()), func(h windows.Handle, _ uint64) bool {
			captured = h
			return result
		})
		if ok != result || captured == 0 {
			t.Fatalf("inspection returned %t with handle %v", ok, captured)
		}
		var created, exited, kernel, user windows.Filetime
		if err := windows.GetProcessTimes(captured, &created, &exited, &kernel, &user); err != windows.ERROR_INVALID_HANDLE {
			t.Fatalf("expected closed process handle, got %v", err)
		}
	}
}
