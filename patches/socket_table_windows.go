package process

import (
	"context"
	"encoding/binary"
	"math/bits"
	"net/netip"
	"strconv"
	"unsafe"

	"github.com/sagernet/sing/common/winiphlpapi"
	"golang.org/x/sys/windows"
)

// Windows stores network-order ports in the low word of a DWORD.
func socketEndpoint(addr netip.Addr, port uint32) netip.AddrPort {
	return netip.AddrPortFrom(addr, bits.ReverseBytes16(uint16(port)))
}

func socketIPv4(raw uint32) netip.Addr {
	var addr [4]byte
	binary.LittleEndian.PutUint32(addr[:], raw)
	return netip.AddrFrom4(addr)
}

func socketIPv6(raw [16]byte, scope uint32) netip.Addr {
	addr := netip.AddrFrom16(raw)
	if scope != 0 {
		addr = addr.WithZone(strconv.FormatUint(uint64(bits.ReverseBytes32(scope)), 10))
	}
	return addr
}

func tcp4SocketRow(row winiphlpapi.MibTcpRowOwnerPid) socketRow {
	if row.DwState != 3 && row.DwState != 5 { // SYN_SENT or ESTABLISHED
		return socketRow{}
	}
	return socketRow{
		local:  socketEndpoint(socketIPv4(row.DwLocalAddr), row.DwLocalPort),
		remote: socketEndpoint(socketIPv4(row.DwRemoteAddr), row.DwRemotePort),
		pid:    row.DwOwningPid,
	}
}

func tcp6SocketRow(row winiphlpapi.MibTcp6RowOwnerPid) socketRow {
	if row.DwState != 3 && row.DwState != 5 { // SYN_SENT or ESTABLISHED
		return socketRow{}
	}
	return socketRow{
		local:  socketEndpoint(socketIPv6(row.UcLocalAddr, row.DwLocalScopeId), row.DwLocalPort),
		remote: socketEndpoint(socketIPv6(row.UcRemoteAddr, row.DwRemoteScopeId), row.DwRemotePort),
		pid:    row.DwOwningPid,
	}
}

func udp4SocketRow(row winiphlpapi.MibUdpRowOwnerPid) socketRow {
	return socketRow{
		local: socketEndpoint(socketIPv4(row.DwLocalAddr), row.DwLocalPort),
		pid:   row.DwOwningPid,
	}
}

func udp6SocketRow(row winiphlpapi.MibUdp6RowOwnerPid) socketRow {
	return socketRow{
		local: socketEndpoint(socketIPv6(row.UcLocalAddr, row.DwLocalScopeId), row.DwLocalPort),
		pid:   row.DwOwningPid,
	}
}

type socketOwnerRow interface {
	winiphlpapi.MibTcpRowOwnerPid | winiphlpapi.MibTcp6RowOwnerPid |
		winiphlpapi.MibUdpRowOwnerPid | winiphlpapi.MibUdp6RowOwnerPid
}

type socketTableAPI struct {
	proc  *windows.LazyProc
	class uint32
}

var (
	socketIPHelper = windows.NewLazySystemDLL("iphlpapi.dll")
	tcpOwnerTable  = socketTableAPI{socketIPHelper.NewProc("GetExtendedTcpTable"), winiphlpapi.TcpTableOwnerPidConnections}
	udpOwnerTable  = socketTableAPI{socketIPHelper.NewProc("GetExtendedUdpTable"), winiphlpapi.UdpTableOwnerPid}
)

type socketTableReader func(family uint32, buf []uint32, size *uint32) error

func (api socketTableAPI) read(family uint32, buf []uint32, size *uint32) error {
	if err := api.proc.Find(); err != nil {
		return err
	}
	// GetExtended*Table returns a DWORD status directly. No sorting, reserved = 0.
	status, _, _ := api.proc.Call(uintptr(unsafe.Pointer(&buf[0])), uintptr(unsafe.Pointer(size)),
		0, uintptr(family), uintptr(api.class), 0)
	if code := uint32(status); code != 0 {
		return windows.Errno(code)
	}
	return nil
}

const (
	maxSocketTableBytes = 16 << 20
	maxSocketTableCalls = 4
)

func readSocketTable[T socketOwnerRow](ctx context.Context, read socketTableReader, family uint32) ([]T, error) {
	// All four pinned row layouts are DWORD-aligned and follow a DWORD count.
	// A count-only buffer suffices for an empty table.
	const header = 4
	var row T
	rowSize := uint32(unsafe.Sizeof(row))
	capacity := uint32(header)
	for attempt := 0; attempt < maxSocketTableCalls; attempt++ {
		if err := ctx.Err(); err != nil {
			return nil, err
		}
		buf := make([]uint32, capacity/header)
		buf[0] = ^uint32(0) // An unwritten count must not look like an empty table.
		size := capacity
		err := read(family, buf, &size)
		if canceled := ctx.Err(); canceled != nil {
			return nil, canceled
		}
		if err == windows.ERROR_INSUFFICIENT_BUFFER {
			if size <= capacity || size > maxSocketTableBytes || size%header != 0 {
				return nil, windows.ERROR_INVALID_DATA
			}
			capacity = size
			continue
		}
		if err != nil {
			return nil, err
		}
		count := buf[0]
		if size < header || size > capacity || size%header != 0 || count > (size-header)/rowSize {
			return nil, windows.ERROR_INVALID_DATA
		}
		if count == 0 {
			return nil, nil
		}
		return unsafe.Slice((*T)(unsafe.Pointer(&buf[1])), count), nil
	}
	return nil, windows.ERROR_INSUFFICIENT_BUFFER
}
