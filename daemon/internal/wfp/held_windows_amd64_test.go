//go:build wfp_lab

package wfp

import (
	"bufio"
	"context"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"golang.org/x/sys/windows"
)

type heldBatch []heldPair

func openHeldBatch(t *testing.T) heldBatch {
	t.Helper()
	return heldBatch{openHeldPair(t, "tcp4"), openHeldPair(t, "udp4"), openHeldPair(t, "tcp6"), openHeldPair(t, "udp6")}
}

func (p *heldPair) observe(t *testing.T, phase string, filters *nativePolicy) (string, error) {
	t.Helper()
	payload := []byte("velum-held-" + phase + "-" + p.network)
	since := eventStamp()
	o, from, err := p.transfer(payload, filters != nil)
	if err != nil {
		return "unconfirmed", err
	}
	result := "delivered"
	var denied error
	if filters != nil {
		denied = windows.WSAEACCES
		result = "blocked"
		// Record socket observations even on failure. A drop does not
		// excuse a single received byte or an unexpected socket error.
		t.Logf("%s %s %s -> %s: sent %d/%d (%v), received %d (%v)",
			phase, p.network, p.source, p.target, o.written, len(payload), o.writeErr, len(o.data), o.readErr)
		if len(o.data) != 0 || from.IsValid() {
			if p.check(o, from, payload, nil, nil, nil) == nil {
				return "delivered", errors.New("held payload delivered with both verified blocks installed")
			}
			return "unexpected-data", errors.New("received data while expecting a denial")
		}
		if !errors.Is(o.writeErr, denied) {
			slot := block4
			if p.source.Addr().Is6() {
				slot = block6
			}
			key := dropKey{since, filters.ids[slot], p.protocol, p.source.Addr(), p.source.Port(), p.target.Port()}
			if err := requireDrop(filters, key); err != nil {
				return "unconfirmed", err
			}
			o.classifiedDrop = true
			t.Logf("%s %s CLASSIFY_DROP matched verified filter %d and held tuple", phase, p.network, key.filterID)
		}
	}
	if err := p.check(o, from, payload, denied, windows.WSAECONNRESET, windows.WSAECONNABORTED); err != nil {
		return "unconfirmed", err
	}
	p.recheck = filters != nil && errors.Is(o.readErr, os.ErrDeadlineExceeded)
	return result, nil
}

func (b heldBatch) exercise(t *testing.T, label string, filters *nativePolicy) {
	t.Helper()
	var results []string
	for i := range b {
		p := &b[i]
		result, err := p.observe(t, label, filters)
		if err != nil {
			t.Errorf("%s %s: %v", label, p.network, err)
		}
		results = append(results, p.network+"="+result)
	}
	if filters == nil && t.Failed() {
		t.FailNow() // Never publish after a failed baseline.
	}
	fmt.Println(label, strings.Join(results, " "))
}

// Each control process keeps its own pre-publication sockets until the
// parent requests one more transfer in the corresponding owner phase.
func TestHostedHeldControl(t *testing.T) {
	if _, err := hostedExecutable(controlName); err != nil {
		t.Fatal(err)
	}
	phase := os.Getenv("VELUM_WFP_CHILD")
	if phase != "ALIVE" && phase != "DEAD" {
		t.Fatal("expected a supervised held control")
	}
	b := openHeldBatch(t)
	b.exercise(t, "WFP_HELD_CONTROL_BASELINE_"+phase, nil)
	in := bufio.NewScanner(os.Stdin)
	if !in.Scan() || in.Text() != phase {
		t.Fatal("missing or unexpected owner phase")
	}
	b.exercise(t, "WFP_HELD_CONTROL_"+phase, nil)
}

func prepareHeld(t *testing.T, phase string, used map[heldTuple]bool) func() {
	t.Helper()
	b := openHeldBatch(t)
	for _, p := range b {
		if used[p.heldTuple] {
			t.Fatalf("reused held tuple: %s %s -> %s", p.network, p.source, p.target)
		}
		used[p.heldTuple] = true
	}
	b.exercise(t, "WFP_HELD_PROBE_BASELINE_"+phase, nil)
	ctx, cancel := context.WithTimeout(t.Context(), 90*time.Second)
	t.Cleanup(cancel)
	path := filepath.Join(os.Getenv("RUNNER_TEMP"), controlName)
	cmd := exec.CommandContext(ctx, path, "-test.run=^TestHostedHeldControl$")
	cmd.Env = append(os.Environ(), "VELUM_WFP_CHILD="+phase)
	cmd.Stderr = os.Stderr
	in, err := cmd.StdinPipe()
	if err != nil {
		t.Fatal(err)
	}
	out, err := cmd.StdoutPipe()
	if err != nil {
		t.Fatal(err)
	}
	if err = cmd.Start(); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() {
		if cmd.ProcessState == nil {
			cancel()
			_ = cmd.Wait()
		}
	})
	scanner := bufio.NewScanner(out)
	expect := func(label string) {
		t.Helper()
		want := label + " tcp4=delivered udp4=delivered tcp6=delivered udp6=delivered"
		for scanner.Scan() {
			line := scanner.Text()
			if !strings.HasPrefix(line, "WFP_") {
				t.Log(line)
				continue
			}
			if line != want {
				t.Fatalf("expected %q from control, got %q", want, line)
			}
			fmt.Println(line)
			return
		}
		t.Fatalf("missing %q from control: %v", want, scanner.Err())
	}
	expect("WFP_HELD_CONTROL_BASELINE_" + phase)
	return func() {
		for _, p := range b {
			defer p.close()
		}
		if err := policySession(t.Context(), verify, func(s *nativePolicy) {
			b.exercise(t, "WFP_HELD_PROBE_"+phase, s)
		}); err != nil {
			t.Fatal(err)
		}
		if _, err := fmt.Fprintln(in, phase); err != nil {
			t.Fatal(err)
		}
		if err := in.Close(); err != nil {
			t.Fatal(err)
		}
		expect("WFP_HELD_CONTROL_" + phase)
		for scanner.Scan() {
			if scanner.Text() != "PASS" {
				t.Fatalf("unexpected control output: %q", scanner.Text())
			}
		}
		if err := errors.Join(scanner.Err(), cmd.Wait(), ctx.Err()); err != nil {
			t.Fatalf("held control %s: %v", phase, err)
		}
		for _, p := range b {
			if p.recheck {
				if err := p.checkQuiet(); err != nil {
					t.Errorf("%s %s after control: %v", phase, p.network, err)
				}
			}
		}
	}
}
