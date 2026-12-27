package main

import (
	"context"
	"testing"
)

func TestProbeStopBeforeStartAndDuringCallback(t *testing.T) {
	var g probeJobs
	g.stop(1)
	called := false
	measure := func(context.Context) int { called = true; return 5 }
	if g.run(1, measure) != 0 || called {
		t.Fatal("delayed cancelled call reached the network")
	}
	ready, done := make(chan struct{}), make(chan int, 1)
	go func() {
		done <- g.run(2, func(ctx context.Context) int {
			close(ready)
			<-ctx.Done()
			return 17 // a stale dialer claims success after it was cancelled
		})
	}()
	<-ready
	if g.run(3, measure) != 0 || called {
		t.Fatal("overlap")
	}
	g.stop(2)
	if <-done != 0 {
		t.Fatal("published expired result")
	}
	if g.run(3, func(ctx context.Context) int {
		g.stop(2)
		if ctx.Err() != nil {
			t.Fatal("old cancellation crossed into a new job")
		}
		return 23
	}) != 23 {
		t.Fatal("subsequent measurement failed")
	}
	if g.run(3, measure) != 0 || called {
		t.Fatal("accepted replay")
	}
}
