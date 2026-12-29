// Copied into the pinned Android sing-box module by android-engine-mod.py.
package v2rayhttp

import (
	"context"
	"net"
	"sync"

	M "github.com/sagernet/sing/common/metadata"
	N "github.com/sagernet/sing/common/network"
)

// BindPool ties a physical connection to its service even while HTTP/2 is
// writing the preface. At that point ResetTransport cannot see it yet.
// Cancelling an individual stream must leave a shared connection usable.
func BindPool(lifetime context.Context, dialer N.Dialer) N.Dialer {
	return &poolDialer{Dialer: dialer, lifetime: lifetime}
}

type poolDialer struct {
	N.Dialer
	lifetime context.Context
}

func (d *poolDialer) DialContext(ctx context.Context, network string, address M.Socksaddr) (net.Conn, error) {
	if err := d.lifetime.Err(); err != nil {
		return nil, err
	}
	dial, cancel := context.WithCancel(ctx)
	stop := context.AfterFunc(d.lifetime, cancel)
	conn, err := d.Dialer.DialContext(dial, network, address)
	stop()
	cancel()
	if err != nil {
		return nil, err
	}

	// The service may already have stopped while the dial was returning.
	// Install the callback before checking cancellation. Use the same closer
	// from the callback and the pool, and unregister it on a normal close.
	closeSocket := sync.OnceValue(conn.Close)
	c := &poolSocket{
		Conn:        conn,
		closeSocket: closeSocket,
		stop:        context.AfterFunc(d.lifetime, func() { _ = closeSocket() }),
	}
	if err := d.lifetime.Err(); err != nil {
		_ = c.Close()
		return nil, err
	}
	return c, nil
}

type poolSocket struct {
	net.Conn
	closeSocket func() error
	stop        func() bool
}

func (c *poolSocket) Close() error {
	c.stop()
	return c.closeSocket()
}

func (c *poolSocket) Upstream() any { return c.Conn }
