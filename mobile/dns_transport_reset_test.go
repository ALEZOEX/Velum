//go:build velum_overlay

package main

import (
	"context"
	"net"
	"sync/atomic"
	"testing"
	"time"

	"github.com/miekg/dns"
	boxdns "github.com/sagernet/sing-box/dns"
	"github.com/sagernet/sing-box/dns/transport"
	"github.com/sagernet/sing-box/log"
	M "github.com/sagernet/sing/common/metadata"
	"github.com/sagernet/sing/common/network"
)

type resetDNSDialer struct {
	network.DefaultDialer
	t      *testing.T
	opened atomic.Int32
}

func (d *resetDNSDialer) DialContext(ctx context.Context, network string, addr M.Socksaddr) (net.Conn, error) {
	conn, err := d.DefaultDialer.DialContext(ctx, network, addr)
	if err == nil {
		d.opened.Add(1)
		d.t.Cleanup(func() { conn.Close() })
	}
	return conn, err
}

func TestDNSUDPTransportReopensAfterClose(t *testing.T) {
	server, err := net.ListenPacket("udp4", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer server.Close()
	dialer := &resetDNSDialer{t: t}
	client := transport.NewUDPRaw(log.NewNOPFactory().Logger(), boxdns.TransportAdapter{},
		dialer, M.SocksaddrFromNet(server.LocalAddr()))

	exchange := func(query *dns.Msg) {
		t.Helper()
		ctx, cancel := context.WithTimeout(t.Context(), 5*time.Second)
		defer cancel()
		deadline, _ := ctx.Deadline()
		if err := server.SetDeadline(deadline); err != nil {
			t.Fatal(err)
		}
		done := make(chan struct{})
		var reply *dns.Msg
		var exchangeErr error
		go func() {
			reply, exchangeErr = client.Exchange(ctx, query)
			close(done)
		}()

		var buf [512]byte
		n, peer, err := server.ReadFrom(buf[:])
		if err != nil {
			t.Fatal(err)
		}
		var received dns.Msg
		if err := received.Unpack(buf[:n]); err != nil {
			t.Fatal(err)
		}
		response := new(dns.Msg).SetReply(&received)
		if query.IsEdns0() != nil {
			response.SetEdns0(4096, false)
			response.IsEdns0().Option = []dns.EDNS0{&dns.EDNS0_PADDING{Padding: make([]byte, 3000)}}
		}
		wire, err := response.Pack()
		if err != nil {
			t.Fatal(err)
		}
		if _, err := server.WriteTo(wire, peer); err != nil {
			t.Fatal(err)
		}
		select {
		case <-done:
		case <-ctx.Done():
			t.Fatal(ctx.Err())
		}
		if exchangeErr != nil {
			t.Fatal(exchangeErr)
		}
		if reply == nil || !reply.Response || reply.Id != query.Id ||
			len(reply.Question) != 1 || reply.Question[0] != query.Question[0] {
			t.Fatalf("unexpected reply for %s (ID %d): %v", query.Question[0].Name, query.Id, reply)
		}
		if query.IsEdns0() != nil && reply.Len() <= 2048 {
			t.Fatalf("short EDNS0 reply: %d bytes", reply.Len())
		}
		if err := client.Close(); err != nil {
			t.Fatal(err)
		}
	}

	// Grow the receive buffer before reset so only Close can trigger a redial for B.
	a := new(dns.Msg).SetQuestion("a.test.", dns.TypeA).SetEdns0(4096, false)
	a.Id = 0xa001
	exchange(a)
	before := dialer.opened.Load()
	b := new(dns.Msg).SetQuestion("b.test.", dns.TypeA)
	b.Id = 0xb002
	exchange(b)
	// The OS may assign the same ephemeral port to a fresh socket.
	if dialer.opened.Load() == before {
		t.Fatal("Exchange after Close reused the previous UDP socket")
	}
}
