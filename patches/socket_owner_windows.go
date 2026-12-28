//go:build windows

package process

import (
	"context"
	"net/netip"
	"os"

	"golang.org/x/sys/windows"
)

func findSocketProcess(ctx context.Context, network string, source, destination netip.AddrPort) (*Info, error) {
	var snapshot windows.Filetime
	windows.GetSystemTimeAsFileTime(&snapshot)
	pid, err := findSocketPID(ctx, network, source, destination)
	if err != nil {
		return nil, err
	}
	handle, err := windows.OpenProcess(windows.PROCESS_QUERY_LIMITED_INFORMATION|windows.SYNCHRONIZE, false, pid)
	if err != nil {
		return nil, err
	}
	defer windows.CloseHandle(handle)

	// Reject a PID recycled between the initial table lookup and OpenProcess.
	var created, exited, kernel, user windows.Filetime
	if err := windows.GetProcessTimes(handle, &created, &exited, &kernel, &user); err != nil {
		return nil, err
	}
	if created.Nanoseconds() >= snapshot.Nanoseconds() {
		return nil, ErrNotFound
	}
	buf := make([]uint16, 32768)
	size := uint32(len(buf))
	if err := windows.QueryFullProcessImageName(handle, 0, &buf[0], &size); err != nil {
		return nil, err
	}
	if size == 0 || size > uint32(len(buf)) {
		return nil, ErrNotFound
	}
	path := windows.UTF16ToString(buf[:size])
	if path == "" {
		return nil, ErrNotFound
	}
	// The tables are snapshots. Recheck ownership while holding the process handle.
	current, err := findSocketPID(ctx, network, source, destination)
	if err != nil {
		return nil, err
	}
	state, err := windows.WaitForSingleObject(handle, 0)
	if err != nil {
		return nil, err
	}
	if current != pid || state != uint32(windows.WAIT_TIMEOUT) {
		return nil, ErrNotFound
	}
	return &Info{ProcessID: pid, ProcessPath: path, UserId: -1}, nil
}

func findSocketPID(ctx context.Context, network string, source, destination netip.AddrPort) (uint32, error) {
	switch network {
	case "tcp":
		return lookupSocketPID(ctx, network, source, destination, tcpOwnerTable.read, tcp4SocketRow, tcp6SocketRow)
	case "udp":
		return lookupSocketPID(ctx, network, source, destination, udpOwnerTable.read, udp4SocketRow, udp6SocketRow)
	default:
		return 0, os.ErrInvalid
	}
}

func lookupSocketPID[V4, V6 socketOwnerRow](ctx context.Context, network string, source, destination netip.AddrPort, read socketTableReader, convert4 func(V4) socketRow, convert6 func(V6) socketRow) (uint32, error) {
	var rows []socketRow
	if source.Addr().Unmap().Is4() {
		table, err := readSocketTable[V4](ctx, read, windows.AF_INET)
		if err != nil {
			return 0, err
		}
		rows = appendSocketRows(rows, table, source.Port(), convert4)
	}
	// Both protocols can have IPv4-mapped endpoints in AF_INET6.
	// An unreadable family cannot establish unique ownership.
	table, err := readSocketTable[V6](ctx, read, windows.AF_INET6)
	if err != nil {
		return 0, err
	}
	rows = appendSocketRows(rows, table, source.Port(), convert6)
	if err := ctx.Err(); err != nil {
		return 0, err
	}
	return matchSocketPID(network, source, destination, rows)
}

func appendSocketRows[T socketOwnerRow](rows []socketRow, table []T, port uint16, convert func(T) socketRow) []socketRow {
	for i := range table {
		if row := convert(table[i]); row.local.Port() == port {
			rows = append(rows, row)
		}
	}
	return rows
}
