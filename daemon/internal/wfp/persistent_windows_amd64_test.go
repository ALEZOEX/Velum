//go:build wfp_lab

package wfp

import (
	"bufio"
	"context"
	"errors"
	"fmt"
	"net"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"golang.org/x/sys/windows"
)

const controlName = "velum-wfp-control.exe"
const ownerReady = "WFP_PROBE_COMMITTED"
const controlOK = "WFP_CONTROL_CONNECTED"

func TestHostedOwner(t *testing.T) {
	if os.Getenv("VELUM_WFP_CHILD") != "owner" {
		t.Fatal("owner requires a supervised launch")
	}
	err := policySession(t.Context(), publish, func() {
		fmt.Println(ownerReady)
		// The parent must kill this process while its BFE session is open.
		time.Sleep(90 * time.Second)
	})
	t.Fatalf("WFP owner unexpectedly returned: %v", err)
}

func checkLoopback(t *testing.T, denied bool) {
	t.Helper()
	for _, address := range []string{"127.0.0.1:0", "[::1]:0"} {
		l, err := net.Listen("tcp", address)
		if err != nil {
			t.Fatal(err)
		}
		target := l.Addr().String()
		c, dialErr := net.DialTimeout("tcp", target, 4*time.Second)
		if c != nil {
			c.Close()
		}
		if err = l.Close(); err != nil {
			t.Fatal(err)
		}
		if denied {
			if !errors.Is(dialErr, windows.WSAEACCES) {
				t.Fatalf("expected WSAEACCES for %s, got %v", target, dialErr)
			}
		} else if dialErr != nil {
			t.Fatalf("control connection to %s: %v", target, dialErr)
		}
	}
}

func TestHostedControl(t *testing.T) {
	if _, err := hostedExecutable(controlName); err != nil {
		t.Fatal(err)
	}
	checkLoopback(t, false)
	fmt.Println(controlOK)
}

func control(t *testing.T) {
	t.Helper()
	ctx, cancel := context.WithTimeout(t.Context(), 15*time.Second)
	defer cancel()
	f := filepath.Join(os.Getenv("RUNNER_TEMP"), controlName)
	out, err := exec.CommandContext(ctx, f, "-test.run=^TestHostedControl$", "-test.v").CombinedOutput()
	if err != nil || !strings.Contains(string(out), controlOK) {
		t.Fatalf("independent control failed: %v, %s", err, out)
	}
}

func cleanHosted(ctx context.Context, op operation) error {
	if err := runPersistent(ctx, op); err != nil {
		return err
	}
	// A second independent session must find no objects at any managed key.
	return runPersistent(ctx, requireClean)
}

func TestHostedCleanup(t *testing.T) {
	if err := cleanHosted(t.Context(), recoverPolicy); err != nil {
		t.Fatal(err)
	}
	t.Log("WFP_CLEAN_VERIFIED")
}

func TestHostedPersistentProbe(t *testing.T) {
	path, err := hostedExecutable(probeName)
	if err != nil {
		t.Fatal(err)
	}
	if err = runPersistent(t.Context(), requireClean); err != nil {
		t.Fatal(err)
	}
	checkLoopback(t, false)
	control(t)
	t.Log("WFP_BASELINE_OK")
	t.Cleanup(func() {
		ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
		defer cancel()
		if err := cleanHosted(ctx, recoverPolicy); err != nil {
			t.Errorf("final WFP recovery: %v", err)
		}
	})
	ctx, cancel := context.WithTimeout(t.Context(), 45*time.Second)
	defer cancel()
	cmd := exec.CommandContext(ctx, path, "-test.run=^TestHostedOwner$", "-test.v")
	cmd.Env = append(os.Environ(), "VELUM_WFP_CHILD=owner")
	cmd.Stderr = os.Stderr
	stdout, err := cmd.StdoutPipe()
	if err != nil {
		t.Fatal(err)
	}
	if err = cmd.Start(); err != nil {
		t.Fatal(err)
	}
	defer func() {
		if cmd.ProcessState == nil {
			_ = cmd.Process.Kill()
			_ = cmd.Wait()
		}
	}()
	scanner := bufio.NewScanner(stdout)
	ready := false
	for scanner.Scan() {
		if scanner.Text() == ownerReady {
			ready = true
			break
		}
		t.Log(scanner.Text())
	}
	if !ready {
		t.Fatalf("WFP owner did not publish: %v", scanner.Err())
	}
	if err = runPersistent(t.Context(), verify); err != nil {
		t.Fatal(err)
	}
	checkLoopback(t, true)
	control(t)
	t.Log("WFP_OWNER_ALIVE_BLOCKED")
	if err = cmd.Process.Kill(); err != nil {
		t.Fatal(err)
	}
	var exit *exec.ExitError
	if err = cmd.Wait(); !errors.As(err, &exit) || ctx.Err() != nil {
		t.Fatalf("owner termination: %v", err)
	}
	if err = runPersistent(t.Context(), verify); err != nil {
		t.Fatal(err)
	}
	checkLoopback(t, true)
	control(t)
	t.Log("WFP_OWNER_DEAD_BLOCKED")
	if err = cleanHosted(t.Context(), removePublished); err != nil {
		t.Fatal(err)
	}
	checkLoopback(t, false)
	control(t)
	t.Log("WFP_CONNECTIONS_RESTORED")
}
