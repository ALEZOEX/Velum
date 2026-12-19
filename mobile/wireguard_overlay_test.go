//go:build velum_overlay && with_wireguard && with_gvisor

package main

import (
	"bytes"
	"crypto/ecdh"
	"encoding/base64"
	"fmt"
	"runtime"
	"strings"
	"sync/atomic"
	"testing"

	"github.com/sagernet/sing-box/experimental/libbox"
	"velum/daemon/wireguardprofile"
)

// Synthetic test material. No keepalive, resolvers or TUN inbound: a refused
// socket must fail the real libbox Start before bind or any peer traffic.
func wgFixture(t *testing.T, authority string) string {
	t.Helper()
	encode := base64.StdEncoding.EncodeToString
	peer, err := ecdh.X25519().NewPrivateKey(bytes.Repeat([]byte{9}, 32))
	if err != nil {
		t.Fatal(err)
	}
	return fmt.Sprintf("[Interface]\nPrivateKey=%s\nAddress=10.77.0.2/32\nDNS=10.77.0.1\n[Peer]\nPublicKey=%s\nEndpoint=%s\nAllowedIPs=10.77.0.0/24\n",
		encode(bytes.Repeat([]byte{7}, 32)), encode(peer.PublicKey().Bytes()), authority)
}

func wgProbeConfig(t *testing.T) string {
	t.Helper()
	p, err := wireguardprofile.Import(wgFixture(t, "192.0.2.1:51820"))
	if err != nil {
		t.Fatal(err)
	}
	endpoint, err := p.EndpointJSON("proxy")
	if err != nil {
		t.Fatal(err)
	}
	return `{"log":{"disabled":true},"route":{"auto_detect_interface":true,"final":"proxy"},"endpoints":[` + string(endpoint) + `]}`
}

func TestWireGuardProtectRefusal(t *testing.T) {
	if err := setupPlatform(t.TempDir()); err != nil {
		t.Fatal(err)
	}
	var calls atomic.Int32
	platform := &androidPlatform{fd: -1, name: "test0", index: 42, mtu: 1500, protect: func(fd int32) bool {
		calls.Add(1)
		return false
	}}
	candidate, _, err := newMobileService(wgProbeConfig(t), platform)
	if err != nil {
		t.Fatal("cannot prepare the WireGuard test service")
	}
	defer candidate.Close()
	if calls.Load() != 0 {
		t.Fatal("WireGuard opened a socket before start")
	}
	err = candidate.Start()
	if err == nil || !strings.Contains(err.Error(), "Android refused socket protection") || calls.Load() == 0 {
		t.Fatal("WireGuard did not propagate the platform's socket refusal during start")
	}
}

func TestWireGuardCandidateLifetime(t *testing.T) {
	if err := setupPlatform(t.TempDir()); err != nil {
		t.Fatal(err)
	}
	// Each gVisor TCP stack starts one dispatcher processor per GOMAXPROCS.
	// Count only those workers. Never print stacks containing credentials.
	workers := func() int {
		stacks := make([]byte, 1<<20)
		n := runtime.Stack(stacks, true)
		if n == len(stacks) {
			t.Fatal("incomplete goroutine census")
		}
		return bytes.Count(stacks[:n], []byte("/transport/tcp.(*processor).start("))
	}
	cfg := wgProbeConfig(t)
	before := workers()
	if err := libbox.CheckConfig(cfg); err != nil {
		t.Fatal("invalid WireGuard test config")
	}
	platform := &androidPlatform{fd: -1, name: "test0", index: 42, mtu: 1500}
	candidate, _, err := newMobileService(cfg, platform)
	if err != nil {
		t.Fatal("cannot prepare the WireGuard test service")
	}
	if err = candidate.Close(); err != nil {
		t.Fatal("cannot discard an unstarted WireGuard candidate")
	}
	if after := workers(); after > before {
		t.Fatalf("config check and abandoned candidate retained %d gVisor TCP workers", after-before)
	}
}
