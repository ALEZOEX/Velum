//go:build linux

package main

import (
	"bytes"
	"context"
	"errors"
	"os"
	"os/exec"
	"runtime"
	"testing"
	"time"

	"golang.org/x/sys/unix"
)

func TestTUNSupervisorReadyAfterDNS(t *testing.T) {
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	stopped := make(chan struct{})
	close(stopped)
	var output bytes.Buffer
	if err := publishTUNReady(ctx, stopped, &output, "eth0"); err == nil || output.Len() != 0 {
		t.Fatal("dead core reported ready", err, output.String())
	}
	cancel()
	if err := publishTUNReady(ctx, nil, &output, "eth0"); !errors.Is(err, context.Canceled) || output.Len() != 0 {
		t.Fatal("cancelled connection reported ready", err, output.String())
	}
	if err := publishTUNReady(context.Background(), make(chan struct{}), &output, "eth0"); err != nil ||
		output.String() != "{\"Error\":\"\",\"Interface\":\"eth0\"}\n" {
		t.Fatal("unexpected startup reply", err, output.String())
	}
}

func TestTUNSupervisorSignalsDuringCleanup(t *testing.T) {
	// Use a disposable process: restoring the default handler on EOF would
	// otherwise terminate the entire test suite.
	if os.Args[len(os.Args)-1] != "supervisor-signal-helper" {
		ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
		defer cancel()
		cmd := exec.CommandContext(ctx, os.Args[0], "-test.run=^TestTUNSupervisorSignalsDuringCleanup$", "--", "supervisor-signal-helper")
		if out, err := cmd.CombinedOutput(); err != nil {
			t.Fatalf("supervisor interrupted after parent EOF: %v\n%s", err, out)
		}
		return
	}

	// Deliver to this thread before returning from the syscall. No other
	// process or process group receives a signal.
	runtime.LockOSThread()
	defer runtime.UnlockOSThread()
	ctx, parentGone, stopSignals := tunSupervisorContext()
	defer stopSignals()
	parentGone()
	if ctx.Err() != context.Canceled {
		t.Fatal("lifeline EOF did not initiate cleanup")
	}
	// The daemon sends SIGINT after closing the lifeline. A service-wide
	// SIGTERM can also arrive before the child is reaped.
	for _, sig := range []unix.Signal{unix.SIGINT, unix.SIGTERM} {
		if err := unix.Tgkill(os.Getpid(), unix.Gettid(), sig); err != nil {
			t.Fatal(err)
		}
	}
}
