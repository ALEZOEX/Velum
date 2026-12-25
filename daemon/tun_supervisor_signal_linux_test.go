//go:build linux

package main

import (
	"context"
	"os"
	"os/exec"
	"runtime"
	"testing"
	"time"

	"golang.org/x/sys/unix"
)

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
