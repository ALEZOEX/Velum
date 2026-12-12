package main

import (
	"errors"
	"net"
	"os/exec"
	"strconv"
	"syscall"
	"testing"
)

// Stop before the first TUN mutation. Both candidate ports must be unavailable
// to unrelated binders even though neither engine has been started.
func TestXHTTPReservesDistinctPortsUntilPreflight(t *testing.T) {
	check, err := exec.LookPath("true")
	if err != nil {
		t.Fatal(err)
	}
	reject := errors.New("stop at preflight")
	s := &service{dir: t.TempDir(), state: "disconnected", core: check, xray: check, tun: true, interfaceName: "lo"}
	var api, bridge string
	s.tunPreflight = func(cfg map[string]any) error {
		api = cfg["experimental"].(map[string]any)["clash_api"].(map[string]any)["external_controller"].(string)
		out := cfg["outbounds"].([]any)[0].(map[string]any)
		bridge = net.JoinHostPort(out["server"].(string), strconv.Itoa(out["server_port"].(int)))
		if api == bridge || api == "127.0.0.1:43347" || bridge == "127.0.0.1:43347" {
			t.Error("engine and inbound ports must be distinct")
		}
		for _, addr := range []string{api, bridge} {
			l, e := net.Listen("tcp4", addr)
			if e == nil {
				l.Close()
			}
			if !errors.Is(e, syscall.EADDRINUSE) {
				t.Errorf("TCP %s not held until launch: %v", addr, e)
			}
		}
		c, e := net.ListenPacket("udp4", bridge)
		if e == nil {
			c.Close()
		}
		if !errors.Is(e, syscall.EADDRINUSE) {
			t.Errorf("Xray UDP port not held: %v", e)
		}
		return reject
	}
	err = s.connectRequest(ConnectRequest{URI: xhttpTestURI, Settings: ConnectionSettings{Mode: "tun", ProxyPort: 43347}})
	if !errors.Is(err, reject) || s.cmd != nil || s.xrayCmd != nil || s.state != "disconnected" {
		t.Fatalf("unexpected start: %v", err)
	}
	for _, addr := range []string{api, bridge} {
		l, e := net.Listen("tcp4", addr)
		if e != nil {
			t.Fatalf("leaked TCP %s: %v", addr, e)
		}
		l.Close()
	}
	c, e := net.ListenPacket("udp4", bridge)
	if e != nil {
		t.Fatalf("leaked UDP: %v", e)
	}
	c.Close()
}
