// Copied into the verified private wireguard-go module for testing only.
package conn

import (
	"bytes"
	"errors"
	"net"
	"net/netip"
	"testing"

	"golang.org/x/net/ipv4"
	"golang.org/x/net/ipv6"
)

func TestVelumPooledDestination(t *testing.T) {
	// Use a closed descriptor. Send must still assemble the destination
	// before the kernel write fails, but no datagram can leave the test.
	udp, err := net.ListenUDP("udp4", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1)})
	if err != nil {
		t.Fatal(err)
	}
	v4, v6 := ipv4.NewPacketConn(udp), ipv6.NewPacketConn(udp)
	if err := udp.Close(); err != nil {
		t.Fatal(err)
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
			bind.ipv4, bind.ipv6 = udp, udp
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
