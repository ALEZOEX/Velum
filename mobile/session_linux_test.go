//go:build velum_overlay && with_gvisor

package main

import (
	"os"
	"sync/atomic"
	"testing"
)

func TestSessionsHandover(t *testing.T) {
	if err := setupPlatform(t.TempDir()); err != nil {
		t.Fatal(err)
	}
	reader, writer, err := os.Pipe()
	if err != nil {
		t.Fatal(err)
	}
	defer reader.Close()
	defer writer.Close()
	fd := int32(reader.Fd())

	const direct = `{"log":{"disabled":true},"outbounds":[{"type":"direct"}]}`
	// libbox queries TUNGETIFF on the borrowed pipe and fails before dup.
	// No TUN device, listener or physical network is needed.
	const invalidTun = `{"log":{"disabled":true},"inbounds":[{"type":"tun","stack":"gvisor","address":["172.28.0.1/30"]}]}`
	var slots sessions
	defer slots.close(true)
	const pendingSocket = 81
	entered, resume := make(chan struct{}), make(chan struct{})
	var calls atomic.Int32
	protect := func(fd int32) bool {
		calls.Add(1)
		if fd == pendingSocket {
			close(entered)
			<-resume
		}
		return true
	}
	prepare := func(config string) *androidPlatform {
		t.Helper()
		p := &androidPlatform{fd: -1, name: "test0", index: 42, mtu: 1500, protect: protect}
		box, routes, err := newMobileService(config, p)
		if err != nil {
			t.Fatal(err)
		}
		slots.candidate = &session{box: box, platform: p, routes: routes}
		return p
	}

	first := prepare(direct)
	if !slots.start(fd) {
		t.Fatal("initial start failed")
	}
	discarded := prepare(direct)
	if slots.start(-1) {
		t.Fatal("accepted a missing descriptor")
	}
	slots.close(false)
	slots.close(false)
	if slots.active == nil || slots.active.platform != first || slots.candidate != nil {
		t.Fatal("discarding a candidate changed the active session")
	}
	failed := prepare(invalidTun)
	// Hold a protection callback across replacement, as a dial worker can.
	result := make(chan error, 1)
	go func() { result <- first.AutoDetectInterfaceControl(pendingSocket) }()
	select {
	case <-entered:
	case err := <-result:
		t.Fatalf("active session skipped socket protection: %v", err)
	}
	started := slots.start(fd)
	close(resume)
	if <-result == nil {
		t.Error("old callback succeeded after handover")
	}
	if started || slots.active != nil || slots.candidate != nil {
		t.Fatal("failed handover retained a session")
	}
	slots.close(true)
	slots.close(true)
	if _, err := reader.Stat(); err != nil {
		t.Fatalf("borrowed descriptor closed: %v", err)
	}
	recovered := prepare(direct)
	if !slots.start(fd) || recovered.AutoDetectInterfaceControl(82) != nil {
		t.Fatal("recovery failed")
	}
	for name, old := range map[string]*androidPlatform{"first": first, "discarded": discarded, "failed": failed} {
		t.Run(name, func(t *testing.T) {
			if old.AutoDetectInterfaceControl(83) == nil {
				t.Error("closed session still authorized a socket")
			}
			if _, err := old.OpenTun(nil); err == nil {
				t.Error("closed session returned a stale descriptor")
			}
		})
	}
	if calls.Load() != 2 {
		t.Error("closed sessions invoked the shared callback")
	}
}
