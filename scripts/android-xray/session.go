// Copied into the verified temporary Xray module by android-engine-mod.py.
// The phone reuses a single Go runtime across VPN profile changes.
package splithttp

import (
	"context"

	"github.com/xtls/xray-core/common/net"
	"github.com/xtls/xray-core/transport/internet"
)

type sessionKey struct{}
type sessionPool struct {
	ctx     context.Context
	clients map[dialerConf]*XmuxManager
}

// WithSession scopes all XHTTP multiplexers to one Android VPN session.
// It must be applied to a cancellable context before core.NewWithContext.
// Requests may detach their own cancellation, but never this lifetime.
func WithSession(ctx context.Context) context.Context {
	return context.WithValue(ctx, sessionKey{}, &sessionPool{
		ctx: ctx, clients: make(map[dialerConf]*XmuxManager),
	})
}

func poolFrom(ctx context.Context) *sessionPool {
	pool, _ := ctx.Value(sessionKey{}).(*sessionPool)
	return pool
}

// The default dialer still runs the mandatory Android socket controller.
// Track the actual connection before TLS/Reality, including idle HTTP/2
// connections. Remove callbacks on normal close to bound long-lived sessions.
func (s *sessionPool) dial(ctx context.Context, dest net.Destination, opts *internet.SocketConfig) (net.Conn, error) {
	if err := s.ctx.Err(); err != nil {
		return nil, err
	}
	dialCtx, cancel := context.WithCancel(ctx)
	stop := context.AfterFunc(s.ctx, cancel)
	conn, err := internet.DialSystem(dialCtx, dest, opts)
	stop()
	cancel()
	if err != nil {
		return nil, err
	}
	if err = s.ctx.Err(); err != nil {
		conn.Close()
		return nil, err
	}
	if packet, ok := conn.(*net.PacketConnWrapper); ok {
		udp := packet.PacketConn
		packet.PacketConn = &sessionPacket{PacketConn: udp, stop: context.AfterFunc(s.ctx, func() { _ = udp.Close() })}
		return packet, nil
	}
	return &sessionTCP{Conn: conn, stop: context.AfterFunc(s.ctx, func() { _ = conn.Close() })}, nil
}

type sessionTCP struct {
	net.Conn
	stop func() bool
}

func (c *sessionTCP) Close() error { c.stop(); return c.Conn.Close() }

type sessionPacket struct {
	net.PacketConn
	stop func() bool
}

func (c *sessionPacket) Close() error { c.stop(); return c.PacketConn.Close() }
