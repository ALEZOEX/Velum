package main

import (
	"net"
	"testing"
)

func TestWindowsTUNRejectsLoopbackForRemotePeer(t *testing.T) {
	// A user can explicitly select a live loopback adapter by name.
	// Its operational flags alone do not make it an uplink to a remote peer.
	adapter := &net.Interface{
		Name:  "Loopback Pseudo-Interface 1",
		Flags: net.FlagUp | net.FlagRunning | net.FlagLoopback,
	}
	lookup := func(name string) (*net.Interface, error) {
		if name != adapter.Name {
			t.Fatalf("unexpected adapter lookup %q", name)
		}
		return adapter, nil
	}
	for _, remote := range []string{"192.0.2.17", "2001:db8::17", "::ffff:192.0.2.17"} {
		if err := validateWindowsTUNEndpoint(remote, adapter.Name, lookup); err == nil {
			t.Errorf("accepted loopback adapter for remote peer %s", remote)
		}
	}
	for _, local := range []string{"127.0.0.1", "::1", "::ffff:127.0.0.1"} {
		if err := validateWindowsTUNEndpoint(local, adapter.Name, lookup); err != nil {
			t.Errorf("local peer %s on loopback: %v", local, err)
		}
	}
}
