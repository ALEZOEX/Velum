// Copied into the verified private wireguard-go module for testing only.
package conn

import (
	"bytes"
	"errors"
	"net"
	"net/netip"
	"runtime"
	"testing"

	"golang.org/x/net/ipv4"
	"golang.org/x/net/ipv6"
)

func TestVelumPooledDestination(t *testing.T) {
	// Linux uses WriteBatch and needs only a closed descriptor. Keep this
	// regression runnable even when IPv6 is disabled on Linux loopback.
	udp4, err := net.ListenUDP("udp4", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1)})
	if err != nil {
		t.Fatal(err)
	}
	udp6 := udp4
	if runtime.GOOS != "linux" {
		// WriteMsgUDP on Windows checks the family before the descriptor.
		udp6, err = net.ListenUDP("udp6", &net.UDPAddr{IP: net.IPv6loopback})
		if err != nil {
			udp4.Close()
			t.Fatal(err)
		}
	}
	v4, v6 := ipv4.NewPacketConn(udp4), ipv6.NewPacketConn(udp6)
	// Send must still assemble the destination, but no packet can leave.
	if err := udp4.Close(); err != nil {
		t.Fatal(err)
	}
	if udp6 != udp4 {
		if err := udp6.Close(); err != nil {
			t.Fatal(err)
		}
	}
	for _, tc := range []struct {
		prev int
		dest string
	}{
		{4, "[2001:db8:18:abcd:9876:1234:ef01:1]:41840"},
		{16, "198.18.0.1:51820"},
		{4, "198.18.0.3:51820"},
		{16, "[fd00:18::1]:51820"},
	} {
		t.Run(tc.dest, func(t *testing.T) {
			// A fresh pool with a deterministic previous length, even when
			// sync.Pool discards its contents under -race or garbage collection.
			bind := NewStdNetBind(nil).(*StdNetBind)
			bind.ipv4, bind.ipv6 = udp4, udp6
			bind.ipv4PC, bind.ipv6PC = v4, v6
			addr := &net.UDPAddr{IP: bytes.Repeat([]byte{0xa5}, 16)[:tc.prev]}
			bind.udpAddrPool.New = func() any { return addr }
			dest := netip.MustParseAddrPort(tc.dest)
			if err := bind.Send([][]byte{{1}}, &StdNetEndpoint{AddrPort: dest}); !errors.Is(err, net.ErrClosed) {
				t.Fatalf("expected a closed socket, got %v", err)
			}
			// No other user of this pool can modify addr.
			if !bytes.Equal(addr.IP, dest.Addr().AsSlice()) || addr.Port != int(dest.Port()) {
				t.Fatalf("previous length %d produced %v, want %v", tc.prev, addr, dest)
			}
		})
	}
}
