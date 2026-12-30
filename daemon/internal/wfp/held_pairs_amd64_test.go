//go:build wfp_lab

package wfp

import (
	"errors"
	"fmt"
	"io"
	"net"
	"net/netip"
	"os"
	"sync"
	"testing"
	"time"
)

type heldTuple struct {
	protocol       byte
	source, target netip.AddrPort
}

// Both endpoints stay open across the policy change. No second dial, peer
// lookup, or port reassignment is possible in transfer.
type heldPair struct {
	heldTuple
	network string
	tx, rx  net.Conn
	close   func()
	recheck bool
}

func openHeldPair(t *testing.T, network string) heldPair {
	t.Helper()
	host := "127.0.0.1"
	if network == "tcp6" || network == "udp6" {
		host = "::1"
	}
	addr := net.JoinHostPort(host, "0")
	p := heldPair{network: network}
	p.close = sync.OnceFunc(func() {
		for _, c := range []net.Conn{p.rx, p.tx} {
			if c != nil {
				if err := c.Close(); err != nil {
					t.Errorf("close held %s socket: %v", network, err)
				}
			}
		}
	})
	t.Cleanup(p.close)
	switch network {
	case "tcp4", "tcp6":
		p.protocol = protocolTCP
		listener, err := net.Listen(network, addr)
		if err != nil {
			t.Fatal(err)
		}
		defer listener.Close()
		if err := listener.(*net.TCPListener).SetDeadline(time.Now().Add(4 * time.Second)); err != nil {
			t.Fatal(err)
		}
		dialer := net.Dialer{Timeout: 4 * time.Second, KeepAlive: -1}
		p.tx, err = dialer.Dial(network, listener.Addr().String())
		if err != nil {
			t.Fatal(err)
		}
		p.rx, err = listener.Accept()
		if err != nil {
			t.Fatal(err)
		}
		if err := p.rx.(*net.TCPConn).SetKeepAlive(false); err != nil {
			t.Fatal(err)
		}
		if p.rx.RemoteAddr().String() != p.tx.LocalAddr().String() {
			t.Fatal("unexpected held TCP peer")
		}
	case "udp4", "udp6":
		p.protocol = protocolUDP
		rx, err := net.ListenUDP(network, &net.UDPAddr{IP: net.ParseIP(host)})
		if err != nil {
			t.Fatal(err)
		}
		p.rx = rx
		p.tx, err = net.DialTimeout(network, rx.LocalAddr().String(), 4*time.Second)
		if err != nil {
			t.Fatal(err)
		}
	default:
		t.Fatal("unsupported held network")
	}
	p.source = netip.MustParseAddrPort(p.tx.LocalAddr().String())
	p.target = netip.MustParseAddrPort(p.rx.LocalAddr().String())
	if p.source.Addr() != netip.MustParseAddr(host) || p.target.Addr() != p.source.Addr() ||
		p.source.Port() == 0 || p.target.Port() == 0 || p.source == p.target ||
		p.tx.RemoteAddr().String() != p.target.String() {
		t.Fatal("unexpected held socket addresses")
	}
	return p
}

func (p heldPair) transfer(payload []byte, blocked bool) (streamObservation, netip.AddrPort, error) {
	var o streamObservation
	var from netip.AddrPort
	if err := p.tx.SetWriteDeadline(time.Now().Add(4 * time.Second)); err != nil {
		return o, from, err
	}
	o.written, o.writeErr = p.tx.Write(payload)
	wait := 4 * time.Second
	if blocked {
		wait = 500 * time.Millisecond
	}
	if err := p.rx.SetReadDeadline(time.Now().Add(wait)); err != nil {
		return o, from, err
	}
	buf := make([]byte, len(payload)+1)
	var n int
	if p.protocol == protocolUDP {
		n, from, o.readErr = p.rx.(*net.UDPConn).ReadFromUDPAddrPort(buf)
	} else if blocked {
		// Stop on the first byte even if the rest never arrives.
		n, o.readErr = p.rx.Read(buf)
	} else {
		n, o.readErr = io.ReadFull(p.rx, buf[:len(payload)])
	}
	o.data = buf[:n]
	return o, from, nil
}

func (p heldPair) check(o streamObservation, from netip.AddrPort, payload []byte, denied, reset, abort error) error {
	if p.protocol == protocolUDP {
		d := datagramObservation{o.written, o.writeErr, from, o.data, o.readErr, o.classifiedDrop}
		return d.check(p.source, payload, denied)
	}
	return o.check(payload, denied, reset, abort)
}

// A matched drop does not rule out delivery on a later retransmission.
// Check the receive queue again after the control runs, without another send.
func (p heldPair) checkQuiet() error {
	if err := p.rx.SetReadDeadline(time.Now().Add(50 * time.Millisecond)); err != nil {
		return err
	}
	var buf [1]byte
	n, err := p.rx.Read(buf[:])
	// A zero-length UDP datagram also counts as delivery.
	if n != 0 || !errors.Is(err, os.ErrDeadlineExceeded) {
		return fmt.Errorf("expected held socket to remain quiet, read %d bytes (%v)", n, err)
	}
	return nil
}

func TestHeldLateDelivery(t *testing.T) {
	for _, network := range []string{"tcp4", "udp4"} {
		t.Run(network, func(t *testing.T) {
			p := openHeldPair(t, network)
			if err := p.checkQuiet(); err != nil {
				t.Fatal(err)
			}
			if _, err := p.tx.Write([]byte("late")); err != nil {
				t.Fatal(err)
			}
			if err := p.checkQuiet(); err == nil {
				t.Fatal("late delivery accepted after initial timeout")
			}
		})
	}
}

// This exercises the actual sockets and repeated transfers without WFP.
func TestHeldLoopbackTransfers(t *testing.T) {
	addrs, err := net.InterfaceAddrs()
	if err != nil {
		t.Fatal(err)
	}
	hasIPv6 := false
	for _, addr := range addrs {
		if ip, ok := addr.(*net.IPNet); ok && ip.IP.Equal(net.IPv6loopback) {
			hasIPv6 = true
		}
	}
	for _, network := range []string{"tcp4", "udp4", "tcp6", "udp6"} {
		t.Run(network, func(t *testing.T) {
			// Local fixture only. The hosted probe always requires both families.
			if (network == "tcp6" || network == "udp6") && !hasIPv6 {
				t.Skip("local host lacks ::1")
			}
			p := openHeldPair(t, network)
			other := openHeldPair(t, network)
			if other.heldTuple == p.heldTuple {
				t.Fatal("duplicate tuple for live and dead owner")
			}
			for _, msg := range []string{"baseline", "second transfer"} {
				payload := []byte(msg)
				o, from, err := p.transfer(payload, false)
				if err != nil {
					t.Fatal(err)
				}
				if err := p.check(o, from, payload, nil, nil, nil); err != nil {
					t.Fatal(err)
				}
			}
			// A real delivery in the denial path must be rejected too.
			payload := []byte("delivered despite policy")
			o, from, err := other.transfer(payload, true)
			if err != nil {
				t.Fatal(err)
			}
			if len(o.data) == 0 {
				t.Fatal("missing test delivery")
			}
			o.classifiedDrop = true
			if err := other.check(o, from, payload, io.ErrClosedPipe, io.EOF, io.ErrUnexpectedEOF); err == nil {
				t.Fatal("delivery accepted as blocked")
			}
		})
	}
}
