//go:build velum_overlay && with_gvisor && with_wireguard

package main

import (
	"context"
	"net"
	"sync"
	"testing"
	"time"

	"github.com/sagernet/sing-box/option"
	"github.com/sagernet/sing-box/transport/v2raygrpclite"
	M "github.com/sagernet/sing/common/metadata"
	N "github.com/sagernet/sing/common/network"
)

// No reader drains the pipe. HTTP/2 has dialled the connection and started
// sending its preface, but the pool cannot publish it until Write returns.
type prefaceConn struct {
	net.Conn
	started     chan struct{}
	stopped     chan struct{}
	start, stop sync.Once
}

func (c *prefaceConn) Write(b []byte) (int, error) {
	c.start.Do(func() { close(c.started) })
	return c.Conn.Write(b)
}
func (c *prefaceConn) Close() error {
	err := c.Conn.Close()
	c.stop.Do(func() { close(c.stopped) })
	return err
}

type prefaceDialer struct {
	N.Dialer
	conn net.Conn
}

func (d *prefaceDialer) DialContext(context.Context, string, M.Socksaddr) (net.Conn, error) {
	return d.conn, nil
}

func TestGRPCSessionClosesUnpublishedSocket(t *testing.T) {
	raw, peer := net.Pipe()
	defer peer.Close()
	defer raw.Close()
	watched := &prefaceConn{Conn: raw, started: make(chan struct{}), stopped: make(chan struct{})}
	lifetime, shutdown := context.WithCancel(t.Context())
	defer shutdown()
	client := v2raygrpclite.NewClient(lifetime, &prefaceDialer{conn: watched}, M.ParseSocksaddr("127.0.0.1:1234"), option.V2RayGRPCOptions{}, nil)
	ctx, cancel := context.WithCancel(t.Context())
	defer cancel()
	stream, err := client.DialContext(ctx)
	if err != nil {
		t.Fatal(err)
	}
	defer stream.Close()
	select {
	case <-watched.started:
	case <-time.After(2 * time.Second):
		t.Fatal("no HTTP/2 preface")
	}
	shutdown()
	cancel()
	if err := client.Close(); err != nil {
		t.Fatal(err)
	}
	select {
	case <-watched.stopped:
	case <-time.After(2 * time.Second):
		t.Fatal("session left an unpublished HTTP/2 connection open")
	}
}
