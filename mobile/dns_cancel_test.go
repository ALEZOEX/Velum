//go:build velum_overlay

package main

import (
	"context"
	"errors"
	"net"
	"testing"
	"time"

	"github.com/miekg/dns"
	boxdns "github.com/sagernet/sing-box/dns"
	"github.com/sagernet/sing-box/dns/transport"
	"github.com/sagernet/sing-box/log"
	M "github.com/sagernet/sing/common/metadata"
	"github.com/sagernet/sing/common/network"
)

type testDNSDialer struct {
	network.DefaultDialer
	t *testing.T
}

func (d *testDNSDialer) DialContext(ctx context.Context, network string, addr M.Socksaddr) (net.Conn, error) {
	conn, err := d.DefaultDialer.DialContext(ctx, network, addr)
	if err == nil {
		// UDPTransport.Close alone does not unblock a pending socket read.
		d.t.Cleanup(func() { conn.Close() })
	}
	return conn, err
}

func TestDNSCancelPreservesConcurrentExchange(t *testing.T) {
	server, err := net.ListenPacket("udp4", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer server.Close()
	if err := server.SetDeadline(time.Now().Add(5 * time.Second)); err != nil {
		t.Fatal(err)
	}
	client := transport.NewUDPRaw(log.NewNOPFactory().Logger(), boxdns.TransportAdapter{},
		&testDNSDialer{t: t}, M.SocksaddrFromNet(server.LocalAddr()))
	t.Cleanup(func() { client.Close() })

	type result struct {
		reply *dns.Msg
		err   error
	}
	// Receipt on the server is the barrier for each outgoing request.
	send := func(ctx context.Context, q *dns.Msg) (<-chan result, *dns.Msg, net.Addr) {
		t.Helper()
		done := make(chan result, 1)
		go func() {
			reply, err := client.Exchange(ctx, q)
			done <- result{reply, err}
		}()
		var buf [512]byte
		n, peer, err := server.ReadFrom(buf[:])
		if err != nil {
			t.Fatal(err)
		}
		var msg dns.Msg
		if err := msg.Unpack(buf[:n]); err != nil {
			t.Fatal(err)
		}
		if len(msg.Question) != 1 || msg.Question[0] != q.Question[0] {
			t.Fatalf("unexpected query %v", msg.Question)
		}
		return done, &msg, peer
	}

	ctxA, cancelA := context.WithTimeout(t.Context(), 5*time.Second)
	defer cancelA()
	ctxB, cancelB := context.WithTimeout(t.Context(), 5*time.Second)
	defer cancelB()
	a, _, _ := send(ctxA, new(dns.Msg).SetQuestion("a.test.", dns.TypeA))
	queryB := new(dns.Msg).SetQuestion("b.test.", dns.TypeA)
	b, receivedB, peer := send(ctxB, queryB)

	// Wait for A to finish before allowing a valid response to B.
	cancelA()
	if got := <-a; !errors.Is(got.err, context.Canceled) {
		t.Fatalf("A returned %v, want context.Canceled", got.err)
	}
	wire, err := new(dns.Msg).SetReply(receivedB).Pack()
	if err != nil {
		t.Fatal(err)
	}
	if _, err := server.WriteTo(wire, peer); err != nil {
		t.Fatal(err)
	}
	got := <-b
	if got.err != nil {
		t.Fatalf("B failed after canceling A: %v (B context error: %v)", got.err, ctxB.Err())
	}
	if got.reply == nil || !got.reply.Response || got.reply.Id != queryB.Id ||
		got.reply.Rcode != dns.RcodeSuccess || len(got.reply.Question) != 1 || got.reply.Question[0] != queryB.Question[0] {
		t.Fatalf("unexpected reply to B: %v", got.reply)
	}
}
