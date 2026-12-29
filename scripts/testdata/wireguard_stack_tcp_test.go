//go:build with_gvisor

// Copied into the private sing-box transport/wireguard package for testing.
package wireguard

import (
	"context"
	"errors"
	"io"
	"net"
	"net/netip"
	"sync"
	"testing"
	"time"

	"github.com/sagernet/gvisor/pkg/tcpip"
	"github.com/sagernet/gvisor/pkg/tcpip/adapters/gonet"
	"github.com/sagernet/gvisor/pkg/tcpip/header"
	"github.com/sagernet/gvisor/pkg/tcpip/link/pipe"
	"github.com/sagernet/gvisor/pkg/tcpip/stack"
	"github.com/sagernet/sing-tun"
)

type synPolicy int

const (
	blackholeFirstPort synPolicy = iota
	blackholeAllPorts
	healthy
	refused
)

// Simulate stale peer state for one TCP tuple. Retransmitting the same
// SYN never helps, but a different source port reaches the real listener.
type velumTCPLink struct {
	*pipe.Endpoint
	cancelOnSYN context.CancelFunc
	policy      synPolicy

	mu    sync.Mutex
	first uint16
	syns  map[uint16]int
}

func (l *velumTCPLink) WritePackets(pkts stack.PacketBufferList) (int, tcpip.Error) {
	var forward stack.PacketBufferList
	for _, pkt := range pkts.AsSlice() {
		if pkt.TransportProtocolNumber == header.TCPProtocolNumber {
			h := header.TCP(pkt.TransportHeader().Slice())
			if h.Flags().Contains(header.TCPFlagSyn) && l.dropSYN(h.SourcePort()) {
				continue
			}
		}
		forward.PushBack(pkt)
	}
	// A dropped SYN still counts as successfully transmitted.
	_, err := l.Endpoint.WritePackets(forward)
	return pkts.Len(), err
}

func (l *velumTCPLink) dropSYN(port uint16) bool {
	l.mu.Lock()
	defer l.mu.Unlock()
	if l.first == 0 {
		l.first = port
		if l.cancelOnSYN != nil {
			l.cancelOnSYN()
		}
	}
	l.syns[port]++
	return l.policy == blackholeAllPorts || (l.policy == blackholeFirstPort && port == l.first)
}

func velumTCPStack(t *testing.T, link stack.LinkEndpoint, addr tcpip.FullAddress, network tcpip.NetworkProtocolNumber) *stack.Stack {
	t.Helper()
	s, err := tun.NewGVisorStack(link)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(s.Destroy)
	pa := tcpip.ProtocolAddress{Protocol: network, AddressWithPrefix: addr.Addr.WithPrefix()}
	if err := s.AddProtocolAddress(addr.NIC, pa, stack.AddressProperties{}); err != nil {
		t.Fatal(err)
	}
	return s
}

func TestVelumWireGuardTCP(t *testing.T) {
	for _, tc := range []struct {
		name, src, dst string
		port           uint16
		policy         synPolicy
		wantPorts      int
		wantErr        error
	}{
		{"IPv4", "192.0.2.1", "192.0.2.2", 0, blackholeFirstPort, 2, nil},
		{"IPv6", "2001:db8::1", "2001:db8::2", 0, blackholeFirstPort, 2, nil},
		{"healthy", "192.0.2.1", "192.0.2.2", 0, healthy, 1, nil},
		{"refused", "192.0.2.1", "192.0.2.2", 0, refused, 1, nil},
		{"outage", "2001:db8::1", "2001:db8::2", 0, blackholeAllPorts, 2, context.DeadlineExceeded},
		{"cancel", "192.0.2.1", "192.0.2.2", 0, blackholeFirstPort, 1, context.Canceled},
		{"fixed-port", "2001:db8::1", "2001:db8::2", 41000, blackholeFirstPort, 1, context.DeadlineExceeded},
	} {
		t.Run(tc.name, func(t *testing.T) {
			t.Parallel()
			src := netip.MustParseAddr(tc.src)
			dst := netip.MustParseAddr(tc.dst)
			network := header.IPv4ProtocolNumber
			if src.Is6() {
				network = header.IPv6ProtocolNumber
			}
			local := tcpip.FullAddress{NIC: tun.DefaultNIC, Addr: tun.AddressFromAddr(src), Port: tc.port}
			remote := tcpip.FullAddress{NIC: tun.DefaultNIC, Addr: tun.AddressFromAddr(dst), Port: 443}
			a, b := pipe.New("", "", 1400)
			link := &velumTCPLink{Endpoint: a, policy: tc.policy, syns: make(map[uint16]int)}
			ctx, cancel := context.WithTimeout(context.Background(), 8*time.Second)
			defer cancel()
			if tc.wantErr == context.Canceled {
				link.cancelOnSYN = cancel
			}
			client := velumTCPStack(t, link, local, network)
			server := velumTCPStack(t, b, remote, network)
			var listener *gonet.TCPListener
			if tc.policy != refused {
				var err error
				listener, err = gonet.ListenTCP(server, remote, network)
				if err != nil {
					t.Fatal(err)
				}
				defer listener.Close()
			}

			conn, err := DialTCPWithBind(ctx, client, local, remote, network)
			if conn != nil {
				defer conn.Close()
			}
			link.mu.Lock()
			first, ports := link.first, len(link.syns)
			link.mu.Unlock()
			if ports != tc.wantPorts {
				t.Fatalf("used %d distinct ports, want %d", ports, tc.wantPorts)
			}
			if tc.policy == refused {
				var op *net.OpError
				if conn != nil || !errors.As(err, &op) || op.Op != "connect" || ctx.Err() != nil {
					t.Fatalf("expected a refusal without retry, got connected=%t err=%v", conn != nil, err)
				}
				return
			}
			if first == 0 || !errors.Is(err, tc.wantErr) {
				t.Fatalf("first SYN port %d, distinct ports %d, dial error %v, want %v", first, ports, err, tc.wantErr)
			}
			if tc.wantErr != nil {
				if conn != nil || (tc.port != 0 && first != tc.port) {
					t.Fatalf("unexpected connection or retry: connected=%t first=%d ports=%d", conn != nil, first, ports)
				}
				return
			}
			if conn == nil {
				t.Fatal("no successful connection")
			}
			stop := context.AfterFunc(ctx, listener.Shutdown)
			defer stop()
			peer, err := listener.Accept()
			if err != nil {
				t.Fatal(err)
			}
			defer peer.Close()
			from := peer.RemoteAddr().(*net.TCPAddr).AddrPort()
			if from.Addr().Unmap() != src || (from.Port() == first) != (tc.policy == healthy) || from != conn.LocalAddr().(*net.TCPAddr).AddrPort() {
				t.Fatalf("peer saw %v, client bound %v, first port %d", from, conn.LocalAddr(), first)
			}
			to := netip.AddrPortFrom(dst, remote.Port)
			if peer.LocalAddr().(*net.TCPAddr).AddrPort() != to || conn.RemoteAddr().(*net.TCPAddr).AddrPort() != to {
				t.Fatalf("client dialed %v, peer accepted on %v, want %v", conn.RemoteAddr(), peer.LocalAddr(), to)
			}
			deadline, _ := ctx.Deadline()
			if err := conn.SetDeadline(deadline); err != nil {
				t.Fatal(err)
			}
			if err := peer.SetDeadline(deadline); err != nil {
				t.Fatal(err)
			}
			const payload = "send once"
			if _, err := io.WriteString(conn, payload); err != nil {
				t.Fatal(err)
			}
			if err := conn.CloseWrite(); err != nil {
				t.Fatal(err)
			}
			got, err := io.ReadAll(io.LimitReader(peer, int64(len(payload)+1)))
			if err != nil || string(got) != payload {
				t.Fatalf("peer read %q, %v, want exactly %q", got, err, payload)
			}
		})
	}
}
