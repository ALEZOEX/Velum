//go:build velum_overlay && go1.25

package main

import (
	"context"
	"errors"
	"net"
	"os"
	"sync"
	"testing"
	"testing/synctest"
	"time"

	"github.com/miekg/dns"
	boxdns "github.com/sagernet/sing-box/dns"
	"github.com/sagernet/sing-box/dns/transport"
	"github.com/sagernet/sing-box/log"
	M "github.com/sagernet/sing/common/metadata"
)

// A dialer may return just after Close requests cancellation. A late successful
// result must be closed without blocking the next network's DNS queries.
type heldDNSDialer struct {
	closeTestDialer
	first   chan context.Context
	release chan struct{}
	dials   chan struct{}
	next    net.Conn
}

func (d *heldDNSDialer) DialContext(ctx context.Context, _ string, _ M.Socksaddr) (net.Conn, error) {
	select {
	case d.dials <- struct{}{}:
		d.first <- ctx
		<-d.release
		return d.conn, nil
	default:
		return d.next, nil
	}
}

func TestDNSUDPResetDuringDial(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		old, oldPeer := net.Pipe()
		fresh, peer := net.Pipe()
		defer oldPeer.Close()
		defer peer.Close()
		defer old.Close()
		defer fresh.Close()
		held := &trackedDNSConn{Conn: old}
		dialer := &heldDNSDialer{
			closeTestDialer: closeTestDialer{held},
			first:           make(chan context.Context, 1),
			release:         make(chan struct{}),
			dials:           make(chan struct{}, 1),
			next:            fresh,
		}
		release := sync.OnceFunc(func() { close(dialer.release) })
		defer release()
		tr := transport.NewUDPRaw(log.NewNOPFactory().Logger(), boxdns.TransportAdapter{}, dialer, M.ParseSocksaddr("192.0.2.1:53"))
		exchange := func(ctx context.Context, name string) <-chan error {
			result := make(chan error, 1)
			go func() {
				query := new(dns.Msg).SetQuestion(name, dns.TypeA)
				reply, err := tr.Exchange(ctx, query)
				if err == nil && (reply == nil || reply.Id != query.Id || !reply.Response) {
					err = errors.New("invalid DNS reply")
				}
				result <- err
			}()
			return result
		}

		original := exchange(t.Context(), "old.test.")
		firstCtx := <-dialer.first
		waitCtx, cancel := context.WithCancel(t.Context())
		waiter := exchange(waitCtx, "wait.test.")
		queued := exchange(t.Context(), "queued.test.")
		synctest.Wait()
		cancel()
		synctest.Wait()
		select {
		case err := <-waiter:
			if !errors.Is(err, context.Canceled) {
				t.Errorf("canceled waiter: %v", err)
			}
		default:
			t.Error("canceled waiter blocked on another query's dial")
		}
		reset := make(chan error, 1)
		go func() { reset <- tr.Close() }()
		synctest.Wait()
		select {
		case err := <-reset:
			if err != nil {
				t.Fatal(err)
			}
		default:
			t.Fatal("Close blocked until the stale dial returned")
		}
		if firstCtx.Err() == nil {
			t.Fatal("old dial still active after Close")
		}
		select {
		case err := <-queued:
			if !errors.Is(err, os.ErrClosed) {
				t.Fatalf("queued request: %v", err)
			}
		default:
			t.Fatal("request from a previous network still waiting")
		}

		if err := peer.SetDeadline(time.Now().Add(time.Second)); err != nil {
			t.Fatal(err)
		}
		current := exchange(t.Context(), "new.test.")
		var buf [512]byte
		n, err := peer.Read(buf[:])
		if err != nil {
			t.Fatal(err)
		}
		var msg dns.Msg
		if err := msg.Unpack(buf[:n]); err != nil || len(msg.Question) != 1 || msg.Question[0].Name != "new.test." {
			t.Fatal("unexpected query on fresh socket")
		}
		release()
		if err := <-original; !errors.Is(err, os.ErrClosed) || !held.closed.Load() {
			t.Fatalf("stale socket closed=%v, exchange=%v", held.closed.Load(), err)
		}
		packed, err := new(dns.Msg).SetReply(&msg).Pack()
		if err != nil {
			t.Fatal(err)
		}
		if _, err := peer.Write(packed); err != nil {
			t.Fatal(err)
		}
		if err := <-current; err != nil {
			t.Fatal(err)
		}
		if err := tr.Close(); err != nil {
			t.Fatal(err)
		}
	})
}
