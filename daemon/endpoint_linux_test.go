//go:build linux

package main

import (
	"net"
	"testing"
)

func TestEndpointSnapshotAfterResume(t *testing.T) {
	link := net.Interface{Name: "wlan0", Index: 7, Flags: net.FlagUp | net.FlagRunning, HardwareAddr: net.HardwareAddr{2, 0, 0, 0, 0, 1}}
	v4 := &net.IPNet{IP: net.ParseIP("192.0.2.10"), Mask: net.CIDRMask(24, 32)}
	v6 := &net.IPNet{IP: net.ParseIP("2001:db8::10"), Mask: net.CIDRMask(64, 128)}
	pinned, err := endpointSnapshotSignature(&link, []net.Addr{v4, v6})
	if err != nil {
		t.Fatal(err)
	}

	// An administratively up device can retain its addresses without carrier.
	link.Flags &^= net.FlagRunning
	if _, err := endpointSnapshotSignature(&link, []net.Addr{v4, v6}); err == nil {
		t.Error("uplink accepted before carrier recovered")
	}
	link.Flags |= net.FlagRunning
	if recovered, err := endpointSnapshotSignature(&link, []net.Addr{v6, v4}); err != nil || recovered != pinned {
		t.Errorf("same uplink rejected after address reordering: %v", err)
	}

	// A replacement can reuse the name, index and both IP addresses.
	link.HardwareAddr = net.HardwareAddr{2, 0, 0, 0, 0, 2}
	if replacement, err := endpointSnapshotSignature(&link, []net.Addr{v4, v6}); err != nil || replacement == pinned {
		t.Errorf("replacement uplink not distinguished: %v", err)
	}
}
