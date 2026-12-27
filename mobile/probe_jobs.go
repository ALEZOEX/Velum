package main

import (
	"context"
	"sync"
)

// Probe numbers are issued once by the Android process. Cancellation can
// arrive before the JNI call starts, while DNS or a queued job is pending.
type probeJobs struct {
	mu           sync.Mutex
	last, active int64
	cancel       context.CancelFunc
}

func (g *probeJobs) run(id int64, measure func(context.Context) int) int {
	g.mu.Lock()
	if id <= g.last || g.active != 0 {
		g.mu.Unlock()
		return 0
	}
	ctx, cancel := context.WithCancel(context.Background())
	g.active, g.last, g.cancel = id, id, cancel
	g.mu.Unlock()
	defer cancel()
	result := measure(ctx)
	g.mu.Lock()
	if g.cancel == nil {
		result = 0
	}
	g.active, g.cancel = 0, nil
	g.mu.Unlock()
	return result
}

func (g *probeJobs) stop(id int64) {
	g.mu.Lock()
	g.last = max(g.last, id)
	var stop context.CancelFunc
	if g.active == id {
		stop, g.cancel = g.cancel, nil
	}
	g.mu.Unlock()
	if stop != nil {
		stop()
	}
}
