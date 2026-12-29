//go:build velum_overlay && with_gvisor && with_wireguard

package main

import (
	"context"
	"errors"
	"net"
	"sync/atomic"
	"testing"
	"testing/synctest"

	"github.com/sagernet/sing-box/transport/v2rayhttp"
	M "github.com/sagernet/sing/common/metadata"
	N "github.com/sagernet/sing/common/network"
)

type blockedPoolDial struct {
	N.Dialer
	run func(context.Context) (net.Conn, error)
}

func (d blockedPoolDial) DialContext(ctx context.Context, _ string, _ M.Socksaddr) (net.Conn, error) {
	return d.run(ctx)
}

type countingPoolConn struct {
	net.Conn
	calls atomic.Int32
}

func (c *countingPoolConn) Close() error {
	c.calls.Add(1)
	return c.Conn.Close()
}

func TestHTTP2SessionRejectsLateDial(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		raw, peer := net.Pipe()
		defer peer.Close()
		defer raw.Close()
		watched := &countingPoolConn{Conn: raw}
		owner, cancel := context.WithCancel(t.Context())
		defer cancel()
		var calls int
		d := v2rayhttp.BindPool(owner, blockedPoolDial{run: func(ctx context.Context) (net.Conn, error) {
			calls++
			<-ctx.Done()
			// Simulate an OS dial finishing concurrently with cancellation.
			return watched, nil
		}})
		done := make(chan error, 1)
		attempt := func() error {
			c, err := d.DialContext(t.Context(), "tcp", M.Socksaddr{})
			if c != nil {
				return errors.New("late socket escaped")
			}
			return err
		}
		go func() { done <- attempt() }()
		synctest.Wait()
		cancel()
		if err := <-done; !errors.Is(err, context.Canceled) {
			t.Fatalf("dial returned %v", err)
		}
		if err := attempt(); !errors.Is(err, context.Canceled) {
			t.Fatalf("second dial returned %v", err)
		}
		synctest.Wait()
		if calls != 1 || watched.calls.Load() != 1 {
			t.Fatal("session allowed another dial or leaked the late socket")
		}
	})
}

func TestHTTP2SessionReleasesSocketOnce(t *testing.T) {
	for _, shutdownFirst := range []bool{false, true} {
		synctest.Test(t, func(t *testing.T) {
			raw, peer := net.Pipe()
			defer peer.Close()
			defer raw.Close()
			watched := &countingPoolConn{Conn: raw}
			owner, shutdown := context.WithCancel(t.Context())
			defer shutdown()
			stream, cancel := context.WithCancel(t.Context())
			defer cancel()
			d := v2rayhttp.BindPool(owner, blockedPoolDial{run: func(context.Context) (net.Conn, error) { return watched, nil }})
			conn, err := d.DialContext(stream, "tcp", M.Socksaddr{})
			if err != nil {
				t.Fatal(err)
			}
			cancel()
			synctest.Wait()
			if watched.calls.Load() != 0 {
				t.Fatal("one request closed the shared connection")
			}
			if shutdownFirst {
				shutdown()
			} else {
				_ = conn.Close()
			}
			synctest.Wait()
			if watched.calls.Load() != 1 {
				t.Fatal("no close on first shutdown path")
			}
			shutdown()
			_ = conn.Close()
			synctest.Wait()
			if watched.calls.Load() != 1 {
				t.Fatal("duplicate physical close")
			}
		})
	}
}
