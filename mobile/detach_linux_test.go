//go:build velum_overlay && with_gvisor

package main

import (
	"os"
	"strings"
	"testing"

	"github.com/sagernet/gvisor/pkg/tcpip/link/fdbased"
	"github.com/sagernet/gvisor/pkg/tcpip/stack"
	tun "github.com/sagernet/sing-tun"
)

func countEvents(t *testing.T) int {
	t.Helper()
	n := 0
	files, err := os.ReadDir("/proc/self/fd")
	if err != nil {
		t.Fatal(err)
	}
	for _, file := range files {
		target, _ := os.Readlink("/proc/self/fd/" + file.Name())
		if strings.Contains(target, "eventfd") {
			n++
		}
	}
	return n
}

// A quiet pipe simulates the idle FD case without ever opening a TUN device.
// Each session must release both its reader and the wakeup FD before reuse.
func TestAndroidEngineDetaches(t *testing.T) {
	r, w, err := os.Pipe()
	if err != nil {
		t.Fatal(err)
	}
	defer r.Close()
	defer w.Close()
	fd := int(r.Fd())
	before := countEvents(t)
	for i := 0; i < 8; i++ {
		ep, err := fdbased.New(&fdbased.Options{FDs: []int{fd}, MTU: 1400})
		if err != nil {
			t.Fatal(err)
		}
		filter := &tun.LinkEndpointFilter{LinkEndpoint: ep}
		filter.Attach(struct{ stack.NetworkDispatcher }{})
		filter.Attach(nil)
		if ep.IsAttached() {
			t.Fatal("old TUN reader is still attached")
		}
		filter.Attach(nil)
	}
	if after := countEvents(t); after != before {
		t.Fatalf("eventfd count %d -> %d", before, after)
	}
}
