//go:build linux && !android

package udpnat

import (
	"context"
	"io"
	"net/netip"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/sagernet/sing/common/buf"
	M "github.com/sagernet/sing/common/metadata"
	N "github.com/sagernet/sing/common/network"
)

type leaseProbe struct {
	lookup  lookupFunc
	lease   leaseFunc
	created chan *natConn
}

func (h *leaseProbe) VelumUDPLease() (lookupFunc, leaseFunc) {
	if h.lookup != nil || h.lease == nil {
		return h.lookup, h.lease
	}
	return func(netip.AddrPort, netip.AddrPort) uint64 { return 1 }, h.lease
}

type snapshotKey struct{}

func (h *leaseProbe) NewPacketConnectionEx(ctx context.Context, conn N.PacketConn, _, _ M.Socksaddr, _ N.CloseHandlerFunc) {
	if h.lease != nil && ctx.Value(snapshotKey{}) == nil {
		panic("missing owner snapshot")
	}
	h.created <- conn.(*natConn)
}

func (h *leaseProbe) next(t *testing.T) *natConn {
	t.Helper()
	select {
	case conn := <-h.created:
		return conn
	case <-time.After(2 * time.Second):
		t.Fatal("session was not created")
		return nil
	}
}

func readProbe(t *testing.T, c *natConn, want string) {
	t.Helper()
	b := buf.New()
	defer b.Release()
	c.SetReadDeadline(time.Now().Add(time.Second))
	if _, err := c.ReadPacket(b); err != nil || string(b.Bytes()) != want {
		t.Fatalf("read %q, %v, want %q", b.Bytes(), err, want)
	}
}

func TestVelumUDPReuse(t *testing.T) {
	src := M.SocksaddrFromNetIP(netip.MustParseAddrPort("192.0.2.1:1234"))
	dst := M.SocksaddrFromNetIP(netip.MustParseAddrPort("192.0.2.2:8080"))
	other := M.SocksaddrFromNetIP(netip.MustParseAddrPort("192.0.2.3:8080"))
	h := &leaseProbe{created: make(chan *natConn, 10)}
	var owner, scans int
	var service *Service
	h.lookup = func(local, remote netip.AddrPort) uint64 {
		if local != src.AddrPort() || !remote.IsValid() {
			t.Fatal("incomplete tuple")
		}
		service.cache.Peek(flowKey{local, remote}) // must be outside the LRU lock
		return uint64(owner)
	}
	h.lease = func(ctx context.Context, observed uint64) (context.Context, func() bool) {
		scans++
		id := int(observed)
		ctx = context.WithValue(ctx, snapshotKey{}, id)
		if id == 0 {
			return ctx, nil
		}
		return ctx, func() bool { return owner == id }
	}
	service = New(h, func(_, _ M.Socksaddr, _ any) (bool, context.Context, N.PacketWriter, N.CloseHandlerFunc) {
		return owner >= 0, context.Background(), nil, nil
	}, time.Minute, true)
	defer service.Purge()
	send := func(target M.Socksaddr, packet string) {
		service.NewPacket([][]byte{[]byte(packet)}, src, target, nil)
	}
	owner = 1
	send(dst, "a")
	a := h.next(t)
	readProbe(t, a, "a")
	send(other, "peer")
	peer := h.next(t)
	readProbe(t, peer, "peer")
	send(dst, "again")
	readProbe(t, a, "again")
	if scans != 2 || !a.SetTimeout(time.Minute) || peer.Timeout() <= 0 {
		t.Fatal("same owner should retain independent destinations")
	}
	owner = 2
	send(dst, "b")
	b := h.next(t)
	readProbe(t, b, "b")
	// The old session on a different peer must not inject into the new socket.
	if err := peer.WritePacket(buf.New(), other); err != io.ErrClosedPipe {
		t.Fatal("late reply crossed owners")
	}
	if a.Timeout() != 0 || a.SetTimeout(time.Second) {
		t.Fatal("stale timer")
	}
	select {
	case <-a.doneChan:
	default:
		t.Fatal("stale owner was not closed")
	}
	owner = 0
	send(dst, "unknown")
	unknown := h.next(t)
	readProbe(t, unknown, "unknown")
	owner = 1
	send(dst, "new")
	fresh := h.next(t)
	readProbe(t, fresh, "new")
	owner = -1
	send(dst, "denied")
	if fresh.Timeout() != 0 || scans != 5 {
		t.Fatal("failed prepare retained the old route")
	}
}

func TestVelumUDPSharedSocket(t *testing.T) {
	// A keeps the original descriptor and executable throughout. Only the
	// diagnostic lookup can see B arrive. B may exit before route creation.
	src := M.SocksaddrFromNetIP(netip.MustParseAddrPort("192.0.2.1:1234"))
	dst := M.SocksaddrFromNetIP(netip.MustParseAddrPort("192.0.2.2:8080"))
	owner := uint64(71)
	var lookups int
	var snapshots []uint64
	h := &leaseProbe{created: make(chan *natConn, 4)}
	h.lookup = func(_, _ netip.AddrPort) uint64 {
		lookups++
		return owner
	}
	h.lease = func(ctx context.Context, id uint64) (context.Context, func() bool) {
		snapshots = append(snapshots, id)
		ctx = context.WithValue(ctx, snapshotKey{}, id)
		if id == 0 {
			return ctx, nil
		}
		return ctx, func() bool { return true }
	}
	var reply replyProbe
	s := New(h, func(_, _ M.Socksaddr, _ any) (bool, context.Context, N.PacketWriter, N.CloseHandlerFunc) {
		owner = 71 // B left before route creation. Never repeat the first lookup.
		return true, context.Background(), &reply, nil
	}, time.Minute, true)
	defer s.Purge()
	send := func(payload string) {
		s.NewPacket([][]byte{[]byte(payload)}, src, dst, nil)
	}
	send("first")
	first := h.next(t)
	readProbe(t, first, "first")
	owner = 0
	if err := first.WritePacket(buf.New(), dst); err != io.ErrClosedPipe || reply.writes != 0 {
		t.Fatal("late reply delivered to a shared port")
	}
	send("shared")
	shared := h.next(t)
	readProbe(t, shared, "shared")
	if first.Timeout() != 0 || shared.owner != 0 || shared.valid != nil {
		t.Fatal("ambiguous datagram retained a direct lease")
	}
	send("recovered")
	readProbe(t, h.next(t), "recovered")
	if lookups != 4 || len(snapshots) != 3 || snapshots[0] != 71 || snapshots[1] != 0 || snapshots[2] != 71 {
		t.Fatalf("lookups %d snapshots %v", lookups, snapshots)
	}
}

func TestVelumUDPParallel(t *testing.T) {
	for _, enabled := range []bool{false, true} {
		h := &leaseProbe{created: make(chan *natConn, 16)}
		if enabled {
			h.lease = func(ctx context.Context, _ uint64) (context.Context, func() bool) {
				return context.WithValue(ctx, snapshotKey{}, 1), func() bool { return true }
			}
		}
		var creates atomic.Int32
		s := New(h, func(_, _ M.Socksaddr, _ any) (bool, context.Context, N.PacketWriter, N.CloseHandlerFunc) {
			creates.Add(1)
			return true, context.Background(), nil, nil
		}, time.Minute, true)
		src := M.SocksaddrFromNetIP(netip.MustParseAddrPort("[2001:db8::1]:1200"))
		dst := M.SocksaddrFromNetIP(netip.MustParseAddrPort("[2001:db8::2]:9000"))
		var group sync.WaitGroup
		for i := 0; i < 16; i++ {
			address := dst
			if !enabled {
				address.Port += uint16(i)
			}
			group.Add(1)
			go func() {
				defer group.Done()
				s.NewPacket([][]byte{[]byte("same")}, src, address, nil)
			}()
		}
		group.Wait()
		if creates.Load() != 1 {
			t.Fatal("duplicate session")
		}
		c := h.next(t)
		for i := 0; i < 16; i++ {
			readProbe(t, c, "same")
		}
		s.Purge()
	}
}

func TestVelumUDPExpired(t *testing.T) {
	for _, name := range []string{"same-flow", "different-flow"} {
		t.Run(name, func(t *testing.T) {
			h := &leaseProbe{created: make(chan *natConn, 1)}
			h.lease = func(ctx context.Context, _ uint64) (context.Context, func() bool) {
				return context.WithValue(ctx, snapshotKey{}, 1), func() bool { return true }
			}
			s := New(h, func(_, _ M.Socksaddr, _ any) (bool, context.Context, N.PacketWriter, N.CloseHandlerFunc) {
				return true, context.Background(), nil, nil
			}, time.Minute, true)
			defer s.Purge()
			src := M.SocksaddrFromNetIP(netip.MustParseAddrPort("192.0.2.1:1234"))
			dst := M.SocksaddrFromNetIP(netip.MustParseAddrPort("192.0.2.2:8080"))
			key := flowKey{src.AddrPort(), dst.AddrPort()}
			stale := &natConn{key: key, doneChan: make(chan struct{}), valid: func() bool { return true }}
			s.cache.AddWithLifetime(key, stale, -time.Second)
			if name == "different-flow" {
				dst.Port++
			}
			s.NewPacket([][]byte{[]byte("fresh")}, src, dst, nil)
			select {
			case <-stale.doneChan:
			default:
				t.Fatal("expired session left open")
			}
			readProbe(t, h.next(t), "fresh")
		})
	}
}

type replyProbe struct{ writes int }

func (w *replyProbe) WritePacket(b *buf.Buffer, _ M.Socksaddr) error {
	w.writes++
	b.Release()
	return nil
}

func TestVelumUDPClosedUnknown(t *testing.T) {
	for _, guarded := range []bool{false, true} {
		h := &leaseProbe{created: make(chan *natConn, 2)}
		if guarded {
			h.lease = func(ctx context.Context, _ uint64) (context.Context, func() bool) {
				return context.WithValue(ctx, snapshotKey{}, 1), nil
			}
		}
		var writer replyProbe
		s := New(h, func(_, _ M.Socksaddr, _ any) (bool, context.Context, N.PacketWriter, N.CloseHandlerFunc) {
			return true, context.Background(), &writer, nil
		}, time.Minute, true)
		src := M.SocksaddrFromNetIP(netip.MustParseAddrPort("192.0.2.1:1234"))
		dst := M.SocksaddrFromNetIP(netip.MustParseAddrPort("192.0.2.2:53"))
		s.NewPacket([][]byte{[]byte("first")}, src, dst, nil)
		first := h.next(t)
		readProbe(t, first, "first")
		if guarded {
			s.NewPacket([][]byte{[]byte("second")}, src, dst, nil)
			readProbe(t, h.next(t), "second")
		} else {
			first.Close()
		}
		err := first.WritePacket(buf.New(), dst)
		if guarded && (err != io.ErrClosedPipe || writer.writes != 0) {
			t.Fatal("closed unknown session forwarded a late reply")
		}
		if !guarded && (err != nil || writer.writes != 1) {
			t.Fatal("changed the unguarded writer")
		}
		s.Purge()
	}
}
