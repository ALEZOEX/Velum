//go:build velum_overlay

package main

import (
	"bytes"
	"context"
	"encoding/binary"
	"errors"
	"net"
	"sync"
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

type ednsDialer struct {
	network.DefaultDialer
	opened atomic.Int32
	onRead func()
}

func (d *ednsDialer) DialContext(ctx context.Context, network string, addr M.Socksaddr) (net.Conn, error) {
	conn, err := d.DefaultDialer.DialContext(ctx, network, addr)
	if err != nil {
		return nil, err
	}
	d.opened.Add(1)
	return &ednsConn{conn, d.onRead}, nil
}

type ednsConn struct {
	net.Conn
	onRead func()
}

func (c *ednsConn) Read(p []byte) (int, error) {
	c.onRead()
	return c.Conn.Read(p)
}

func TestDNSUDPTransportEDNS(t *testing.T) {
	t.Run("grow_with_pending_query", func(t *testing.T) { checkEDNSExchange(t, false) })
	t.Run("redial_after_sole_cancel", func(t *testing.T) { checkEDNSExchange(t, true) })
}

func checkEDNSExchange(t *testing.T, cancelFirst bool) {
	ctx, cancel := context.WithTimeout(t.Context(), 5*time.Second)
	defer cancel()
	server, err := net.ListenPacket("udp4", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer server.Close()
	deadline, _ := ctx.Deadline()
	if err := server.SetDeadline(deadline); err != nil {
		t.Fatal(err)
	}
	reading := make(chan struct{})
	dialer := &ednsDialer{onRead: sync.OnceFunc(func() { close(reading) })}
	client := transport.NewUDPRaw(log.NewNOPFactory().Logger(), boxdns.TransportAdapter{},
		dialer, M.SocksaddrFromNet(server.LocalAddr()))
	defer client.Close()

	type result struct {
		reply *dns.Msg
		err   error
	}
	type pending struct {
		done    <-chan result
		peer    net.Addr
		request dns.Msg
		id      uint16
	}
	start := func(queryCtx context.Context, id uint16, name string, size uint16) pending {
		t.Helper()
		query := new(dns.Msg).SetQuestion(name, dns.TypeA).SetEdns0(size, false)
		query.Id = id
		done := make(chan result, 1)
		go func() {
			reply, err := client.Exchange(queryCtx, query)
			done <- result{reply, err}
		}()
		var packet [512]byte
		n, peer, err := server.ReadFrom(packet[:])
		if err != nil {
			t.Fatal(err)
		}
		var received dns.Msg
		if err := received.Unpack(packet[:n]); err != nil {
			t.Fatal(err)
		}
		if len(received.Question) != 1 || received.Question[0] != query.Question[0] ||
			received.IsEdns0() == nil || received.IsEdns0().UDPSize() != size {
			t.Fatalf("unexpected query for %s: %v", name, &received)
		}
		return pending{done, peer, received, id}
	}
	wait := func(p pending) result {
		t.Helper()
		select {
		case got := <-p.done:
			return got
		case <-ctx.Done():
			t.Fatalf("waiting for %s: %v", p.request.Question[0].Name, ctx.Err())
			return result{}
		}
	}
	answer := func(p pending, padding int) {
		t.Helper()
		response := new(dns.Msg).SetReply(&p.request).SetEdns0(p.request.IsEdns0().UDPSize(), false)
		if padding > 0 {
			response.IsEdns0().Option = []dns.EDNS0{&dns.EDNS0_PADDING{Padding: make([]byte, padding)}}
		}
		wire, err := response.Pack()
		if err != nil {
			t.Fatal(err)
		}
		if _, err := server.WriteTo(wire, p.peer); err != nil {
			t.Fatal(err)
		}
		got := wait(p)
		if got.err != nil || got.reply == nil {
			t.Fatalf("exchange for %s failed: %v", p.request.Question[0].Name, got.err)
		}
		// Exchange restores the caller's ID. Every other byte must survive.
		binary.BigEndian.PutUint16(wire, p.id)
		actual, err := got.reply.Pack()
		if err != nil || !bytes.Equal(actual, wire) {
			t.Fatalf("reply for %s: got ID %d, %d bytes (%v), want ID %d, %d bytes",
				p.request.Question[0].Name, got.reply.Id, len(actual), err, p.id, len(wire))
		}
	}

	firstCtx, cancelQuery := context.WithCancel(ctx)
	defer cancelQuery()
	firstSize := uint16(1232)
	if cancelFirst {
		// Keep EDNS constant to isolate the reason for redialing.
		firstSize = 4096
	}
	first := start(firstCtx, 0xa001, "first.test.", firstSize)
	// Ensure the reader has selected its buffer before advertising a larger size.
	select {
	case <-reading:
	case <-ctx.Done():
		t.Fatal(ctx.Err())
	}
	wantDials := int32(1)
	if cancelFirst {
		cancelQuery()
		if got := wait(first); !errors.Is(got.err, context.Canceled) || got.reply != nil {
			t.Fatalf("canceled exchange returned %v, %v", got.reply, got.err)
		}
		wantDials = 2
	}
	second := start(ctx, 0xb002, "large.test.", 4096)
	answer(second, 3000)
	if !cancelFirst {
		answer(first, 0)
	}
	if got := dialer.opened.Load(); got != wantDials {
		t.Fatalf("opened %d sockets, want %d", got, wantDials)
	}
}
