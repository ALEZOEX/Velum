//go:build android || velum_overlay

package main

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"net"
	"net/netip"
	"sync"
	"sync/atomic"
	"syscall"

	"github.com/xtls/xray-core/core"
	"github.com/xtls/xray-core/transport/internet"
	"github.com/xtls/xray-core/transport/internet/splithttp"
	"velum/daemon/profile"
)

// Xray's system dialer is process-wide. Register once, before starting the
// first instance. Never acquire the service executor's lock from a dial.
type xhttpRoute struct {
	endpoint netip.AddrPort
	protect  func(int32) bool
}

var activeRoute atomic.Pointer[xhttpRoute]
var registerController = sync.OnceValue(func() error {
	return internet.RegisterDialerController(controlXHTTP)
})

func controlXHTTP(network, address string, raw syscall.RawConn) error {
	route := activeRoute.Load()
	peer, err := netip.ParseAddrPort(address)
	if err != nil || route == nil || route.protect == nil || peer != route.endpoint {
		return errors.New("no active Android route for XHTTP")
	}
	switch network {
	case "tcp", "tcp4", "tcp6", "udp", "udp4", "udp6":
	default:
		return errors.New("unsupported XHTTP socket")
	}
	protected := false
	if err := raw.Control(func(fd uintptr) {
		protected = route.protect(int32(fd))
	}); err != nil {
		return err
	}
	if !protected || activeRoute.Load() != route {
		return errors.New("Android refused XHTTP socket protection")
	}
	return nil
}

// Instances are started and disposed by the serial VPN executor. An unused
// candidate can be closed without revoking the active profile's route.
type xhttpBridge struct {
	cancel   context.CancelFunc
	instance *core.Instance
	route    xhttpRoute
}

func (b *xhttpBridge) activate(protect func(int32) bool) {
	if b == nil {
		return
	}
	b.route.protect = protect
	activeRoute.Store(&b.route)
}
func (b *xhttpBridge) close() {
	if b == nil || b.instance == nil {
		return
	}
	activeRoute.CompareAndSwap(&b.route, nil)
	b.cancel()
	_ = b.instance.Close()
	b.instance = nil
}

func prepareSession(body []byte, address, directory string) (string, *xhttpBridge, error) {
	r, err := parseRequest(body)
	if err != nil {
		return "", nil, err
	}
	return prepareParsedSession(context.Background(), r, address, directory)
}

func prepareParsedSession(ctx context.Context, r request, address, directory string) (string, *xhttpBridge, error) {
	// Both the native transport and the local Xray bridge use the same
	// verified, offline snapshot before configuring any candidate.
	if err := r.Settings.LoadGeo(ctx, geoDir(directory)); err != nil {
		return "", nil, err
	}
	if !profile.IsXHTTP(r.URI) {
		cfg, err := prepareNative(r, address)
		return cfg, nil, err
	}
	x, err := profile.ParseXHTTP(r.URI)
	if err != nil {
		return "", nil, err
	}
	ip, err := netip.ParseAddr(address)
	if err != nil || ip.Zone() != "" || ip.Unmap().IsLoopback() {
		return "", nil, errors.New("invalid XHTTP server address")
	}
	if err = registerController(); err != nil {
		return "", nil, err
	}
	// Hold an ephemeral loopback port until both configurations parse. Xray
	// owns the listener after Start. A collision fails before the TUN handoff.
	reservation, err := net.ListenTCP("tcp4", &net.TCPAddr{IP: net.IPv4(127, 0, 0, 1)})
	if err != nil {
		return "", nil, err
	}
	defer reservation.Close()
	port := reservation.Addr().(*net.TCPAddr).Port
	config, socks, err := x.AndroidConfig(ip, port)
	if err != nil {
		return "", nil, err
	}
	// Only the internal hop is local. The remote connection is opened by
	// controlXHTTP on the Android Network that resolved the endpoint.
	socks["inet4_bind_address"] = "127.0.0.1"
	cfg, err := mobileConfig(r, socks)
	if err != nil {
		return "", nil, err
	}
	wire, err := json.Marshal(config)
	if err != nil {
		return "", nil, err
	}
	parsed, err := core.LoadConfig("json", bytes.NewReader(wire))
	if err != nil {
		return "", nil, err
	}
	ctx, cancel := context.WithCancel(ctx)
	instance, err := core.NewWithContext(splithttp.WithSession(ctx), parsed)
	if err != nil {
		cancel()
		return "", nil, err
	}
	b := &xhttpBridge{cancel: cancel, instance: instance, route: xhttpRoute{endpoint: netip.AddrPortFrom(ip.Unmap(), uint16(x.Port))}}
	if err = reservation.Close(); err == nil {
		err = instance.Start()
	}
	if err != nil {
		b.close()
		return "", nil, err
	}
	return cfg, b, nil
}
