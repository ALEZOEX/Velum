//go:build windows

package process

import (
	"context"
	"net/netip"
	"os"
	"runtime"

	"github.com/sagernet/sing/common/winiphlpapi"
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
	if err := ctx.Err(); err != nil {
		return 0, err
	}
	var rows []socketRow
	ipv4 := source.Addr().Unmap().Is4()
	switch network {
	case "tcp":
		if ipv4 {
			table, err := readSocketTable(winiphlpapi.GetExtendedTcpTable)
			if err != nil {
				return 0, err
			}
			rows = socketRows(table, tcp4SocketRow)
		} else {
			table, err := readSocketTable(winiphlpapi.GetExtendedTcp6Table)
			if err != nil {
				return 0, err
			}
			rows = socketRows(table, tcp6SocketRow)
		}
	case "udp":
		if ipv4 {
			table, err := readSocketTable(winiphlpapi.GetExtendedUdpTable)
			if err != nil {
				return 0, err
			}
			rows = socketRows(table, udp4SocketRow)
		}
		// IPv6 wildcard binds can also send IPv4 on dual-stack sockets.
		table, err := readSocketTable(winiphlpapi.GetExtendedUdp6Table)
		if err != nil {
			return 0, err
		}
		rows = append(rows, socketRows(table, udp6SocketRow)...)
	default:
		return 0, os.ErrInvalid
	}
	if err := ctx.Err(); err != nil {
		return 0, err
	}
	return matchSocketPID(network, source, destination, rows)
}

func socketRows[T any](table []T, convert func(T) socketRow) []socketRow {
	rows := make([]socketRow, len(table))
	for i := range table {
		rows[i] = convert(table[i])
	}
	return rows
}

// The pinned helper indexes table[4] even for a count-only empty table.
// A missing family cannot establish unique ownership on a dual-stack port.
func readSocketTable[T any](read func() ([]T, error)) (table []T, err error) {
	defer func() {
		if failure := recover(); failure != nil {
			if _, ok := failure.(runtime.Error); !ok {
				panic(failure)
			}
			table, err = nil, ErrNotFound
		}
	}()
	return read()
}
