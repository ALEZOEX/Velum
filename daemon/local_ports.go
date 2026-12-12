package main

import (
	"errors"
	"net"
)

// Keep the port bound across all candidate checks and old-session teardown.
// The engines accept addresses, not inherited listeners. Release each socket
// just before its own engine starts, then verify the actual protocol.
type localPort struct {
	address string
	tcp     *net.TCPListener
	udp     *net.UDPConn
}

func (p *localPort) release() error {
	var err error
	if p.udp != nil {
		err = p.udp.Close()
		p.udp = nil
	}
	if p.tcp != nil {
		err = errors.Join(err, p.tcp.Close())
		p.tcp = nil
	}
	return err
}

func reserveLocalPort(proxyPort int, withUDP bool) (*localPort, error) {
	loopback := net.IPv4(127, 0, 0, 1)
	// A user-selected mixed inbound or a UDP-only listener can occupy a
	// kernel-selected TCP port. Bound retries also cover port exhaustion.
	for attempt := 0; attempt < 8; attempt++ {
		tcp, err := net.ListenTCP("tcp4", &net.TCPAddr{IP: loopback})
		if err != nil {
			return nil, err
		}
		port := tcp.Addr().(*net.TCPAddr).Port
		if port == proxyPort {
			if err = tcp.Close(); err != nil {
				return nil, err
			}
			continue
		}
		p := &localPort{address: tcp.Addr().String(), tcp: tcp}
		if withUDP {
			p.udp, err = net.ListenUDP("udp4", &net.UDPAddr{IP: loopback, Port: port})
			if err != nil {
				if closeErr := p.release(); closeErr != nil {
					return nil, errors.Join(err, closeErr)
				}
				continue
			}
		}
		return p, nil
	}
	return nil, errors.New("нет свободного локального порта для ядра")
}
