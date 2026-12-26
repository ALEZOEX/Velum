//go:build velum_overlay && go1.25

package main

import (
	"context"
	"errors"
	"net"
	"sync/atomic"
	"testing"
	"testing/synctest"
	"time"

	"github.com/miekg/dns"
	boxdns "github.com/sagernet/sing-box/dns"
	"github.com/sagernet/sing-box/dns/transport"
	"github.com/sagernet/sing-box/log"
	M "github.com/sagernet/sing/common/metadata"
)

type closeTestDialer struct{ conn net.Conn }

func (d closeTestDialer) DialContext(_ context.Context, network string, _ M.Socksaddr) (net.Conn, error) {
	if network != "udp" {
		return nil, errors.New("expected UDP")
	}
	return d.conn, nil
}

func (closeTestDialer) ListenPacket(context.Context, M.Socksaddr) (net.PacketConn, error) {
	return nil, errors.New("unexpected ListenPacket")
}

type trackedDNSConn struct {
	net.Conn
	closed, reading atomic.Bool
}

func (c *trackedDNSConn) Read(p []byte) (int, error) {
	c.reading.Store(true)
	defer c.reading.Store(false)
	return c.Conn.Read(p)
}

func (c *trackedDNSConn) Close() error {
	c.closed.Store(true)
	return c.Conn.Close()
}

func TestDNSUDPTransportClose(t *testing.T) {
	for _, stage := range []string{"after_reply", "awaiting_reply"} {
		t.Run(stage, func(t *testing.T) {
			synctest.Test(t, func(t *testing.T) {
				checkDNSUDPTransportClose(t, stage == "after_reply")
			})
		})
	}
}

func checkDNSUDPTransportClose(t *testing.T, replyBeforeClose bool) {
	client, peer := net.Pipe()
	defer client.Close()
	defer peer.Close()
	if err := peer.SetDeadline(time.Now().Add(time.Second)); err != nil {
		t.Fatal(err)
	}
	conn := &trackedDNSConn{Conn: client}
	tr := transport.NewUDPRaw(log.NewNOPFactory().Logger(), boxdns.TransportAdapter{},
		closeTestDialer{conn}, M.ParseSocksaddr("192.0.2.1:53"))
	query := new(dns.Msg).SetQuestion("close.test.", dns.TypeA)
	done := make(chan error, 1)
	go func() {
		reply, err := tr.Exchange(t.Context(), query)
		if err == nil && (reply == nil || !reply.Response || reply.Id != query.Id) {
			err = errors.New("invalid DNS reply")
		}
		done <- err
	}()

	var wire [512]byte
	n, err := peer.Read(wire[:])
	if err != nil {
		t.Fatal(err)
	}
	if replyBeforeClose {
		var request dns.Msg
		if err := request.Unpack(wire[:n]); err != nil {
			t.Fatal(err)
		}
		response, err := new(dns.Msg).SetReply(&request).Pack()
		if err != nil {
			t.Fatal(err)
		}
		if _, err := peer.Write(response); err != nil {
			t.Fatal(err)
		}
		if err := <-done; err != nil {
			t.Fatal(err)
		}
	}

	// Wait for the receiver to block in Read and any pending Exchange
	// to enter its select. Keep the peer open throughout both checks.
	synctest.Wait()
	if !conn.reading.Load() || len(done) != 0 {
		t.Fatal("expected receiver waiting for a packet and no early result")
	}
	if err := tr.Close(); err != nil {
		t.Fatal(err)
	}
	synctest.Wait()
	if !conn.closed.Load() {
		t.Error("transport left the UDP connection open")
	}
	if conn.reading.Load() {
		t.Error("receiver still blocked in Read after Close")
	}
	if !replyBeforeClose {
		select {
		case err := <-done:
			if err == nil {
				t.Error("pending Exchange succeeded without a reply")
			}
		default:
			t.Error("pending Exchange did not return after Close")
		}
	}
}
