package process

import (
	"encoding/binary"
	"math/bits"
	"net/netip"
	"strconv"

	"github.com/sagernet/sing/common/winiphlpapi"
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
