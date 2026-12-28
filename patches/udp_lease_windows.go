//go:build windows

package process

import (
	"context"
	"net/netip"

	"golang.org/x/sys/windows"
)

type udpOwnerKey struct{}

func udpFiletime(t windows.Filetime) uint64 {
	return uint64(t.HighDateTime)<<32 | uint64(t.LowDateTime)
}

// Keep the handle only for this check, including the second table read or
// image lookup. Discard the result if the process exited during inspection.
func withUDPProcess(ctx context.Context, pid uint32, inspect func(windows.Handle, uint64) bool) (ok bool) {
	if pid == 0 || pid == 4 || ctx.Err() != nil {
		return false
	}
	h, err := windows.OpenProcess(windows.PROCESS_QUERY_LIMITED_INFORMATION|windows.SYNCHRONIZE, false, pid)
	if err != nil {
		return false
	}
	defer func() {
		if windows.CloseHandle(h) != nil {
			ok = false
		}
	}()
	var created, exited, kernel, user windows.Filetime
	if windows.GetProcessTimes(h, &created, &exited, &kernel, &user) != nil {
		return false
	}
	start := udpFiletime(created)
	if start == 0 || ctx.Err() != nil || !inspect(h, start) {
		return false
	}
	state, err := windows.WaitForSingleObject(h, 0)
	return err == nil && state == uint32(windows.WAIT_TIMEOUT) && ctx.Err() == nil
}

// UDPSocketID identifies the owning process instance, not a particular
// socket. Windows UDP owner tables expose only the local binding and PID.
func UDPSocketID(ctx context.Context, src, dst netip.AddrPort) [2]uint64 {
	var snapshot windows.Filetime
	windows.GetSystemTimeAsFileTime(&snapshot)
	return udpSocketID(ctx, udpFiletime(snapshot), func() (uint32, error) {
		return findSocketPID(ctx, "udp", src, dst)
	})
}

func udpSocketID(ctx context.Context, snapshot uint64, lookup func() (uint32, error)) [2]uint64 {
	if ctx.Err() != nil {
		return [2]uint64{}
	}
	pid, err := lookup()
	if err != nil {
		return [2]uint64{}
	}
	var owner [2]uint64
	if !withUDPProcess(ctx, pid, func(_ windows.Handle, start uint64) bool {
		// A PID recycled since the first read cannot establish ownership.
		if start >= snapshot {
			return false
		}
		current, err := lookup()
		owner = [2]uint64{uint64(pid), start}
		return err == nil && current == pid
	}) {
		return [2]uint64{}
	}
	return owner
}

// LeaseUDP resolves the image on a cache miss. An explicit empty Info
// prevents the router from retrying against a later owner of this port.
func LeaseUDP(ctx context.Context, owner [2]uint64) (context.Context, func() bool) {
	info := &Info{UserId: -1}
	var valid func() bool
	pid := uint32(owner[0])
	var path string
	if uint64(pid) == owner[0] && owner[1] != 0 && withUDPProcess(ctx, pid, func(h windows.Handle, start uint64) bool {
		if start != owner[1] {
			return false
		}
		buf := make([]uint16, 32768)
		size := uint32(len(buf))
		if windows.QueryFullProcessImageName(h, 0, &buf[0], &size) != nil || size == 0 || size > uint32(len(buf)) {
			return false
		}
		path = windows.UTF16ToString(buf[:size])
		return path != ""
	}) {
		info.ProcessID, info.ProcessPath = pid, path
		// The cache compares a fresh UDPSocketID before every use, in
		// both directions. No process handle survives the initial lookup.
		valid = func() bool { return ctx.Err() == nil }
	}
	return context.WithValue(ctx, udpOwnerKey{}, info), valid
}

func UDPProcessInfo(ctx context.Context) *Info {
	info, _ := ctx.Value(udpOwnerKey{}).(*Info)
	return info
}
