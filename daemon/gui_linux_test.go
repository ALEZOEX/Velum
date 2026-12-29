package main

import (
	"bytes"
	"context"
	"errors"
	"flag"
	"os"
	"testing"
	"time"

	"golang.org/x/sys/unix"
)

func TestLinuxLaunchMode(t *testing.T) {
	t.Setenv("INVOCATION_ID", "unrelated-worker")
	t.Setenv("JOURNAL_STREAM", "1:123")
	t.Setenv("VELUM_OWNER_UID", "")
	if err := os.Unsetenv("VELUM_OWNER_UID"); err != nil {
		t.Fatal(err)
	}
	cfg := daemonConfig{tunAllowed: true, tokenFile: "/run/test/token"}
	if got := cfg.launchMode(); got != "console" {
		t.Fatalf("standalone daemon under a service manager: %q", got)
	}
	legacy := cfg
	legacy.tokenFile = "/etc/velum/token"
	if got := legacy.launchMode(); got != "systemd" {
		t.Fatalf("installed daemon without helper: %q", got)
	}
	for _, owner := range []string{"1000", "", "unexpected"} {
		t.Setenv("VELUM_OWNER_UID", owner)
		if got := cfg.launchMode(); got != "systemd" {
			t.Fatalf("managed lookup must not fall back to console for %q", owner)
		}
	}
	cfg.managedBy = "console"
	if cfg.launchMode() != "console" {
		t.Fatal("explicit GUI mode overridden by the environment")
	}
}

func guiPair(t *testing.T, socket bool) (*os.File, *os.File) {
	t.Helper()
	var in, peer *os.File
	if socket {
		fds, err := unix.Socketpair(unix.AF_UNIX, unix.SOCK_STREAM|unix.SOCK_CLOEXEC, 0)
		if err != nil {
			t.Fatal(err)
		}
		in, peer = os.NewFile(uintptr(fds[0]), "stdin"), os.NewFile(uintptr(fds[1]), "peer")
	} else {
		var err error
		in, peer, err = os.Pipe()
		if err != nil {
			t.Fatal(err)
		}
	}
	t.Cleanup(func() { in.Close(); peer.Close() })
	return in, peer
}

func TestGUIProxyConfig(t *testing.T) {
	t.Setenv("INVOCATION_ID", "desktop")
	t.Setenv("JOURNAL_STREAM", "desktop")
	in, out := guiPair(t, false)
	sock, _ := guiPair(t, true)
	file, err := os.CreateTemp(t.TempDir(), "regular")
	if err != nil {
		t.Fatal(err)
	}
	defer file.Close()
	for _, tc := range []struct {
		fd    *os.File
		arg   string
		valid bool
	}{
		{in, "", true}, {sock, "", true}, {out, "", false}, {file, "", false},
		{in, "--tun", false}, {in, "--tun=false", false}, {in, "--service=run", false},
		{in, "--service-account=", false}, {in, "stray", false},
	} {
		flags := flag.NewFlagSet("velumd", flag.ContinueOnError)
		flags.Bool("tun", false, "")
		flags.String("service", "", "")
		flags.String("service-account", "", "")
		if tc.arg != "" {
			if err := flags.Parse([]string{tc.arg}); err != nil {
				t.Fatal(err)
			}
		}
		var cfg daemonConfig
		err := configureGUIProxy(&cfg, flags, int(tc.fd.Fd()))
		if (err == nil) != tc.valid || tc.valid && cfg.managedBy != "console" {
			t.Errorf("stdin %s arg %q: managedBy=%q err=%v", tc.fd.Name(), tc.arg, cfg.managedBy, err)
		}
	}
}

func TestGUIProxyLifetime(t *testing.T) {
	for _, event := range []string{"pipe EOF", "socket EOF", "input", "early EOF", "server failure", "signal"} {
		t.Run(event, func(t *testing.T) {
			in, peer := guiPair(t, event == "socket EOF")
			ctx, cancel := context.WithCancel(context.Background())
			defer cancel()
			wantReady := "Velum GUI proxy ready\n"
			if event == "early EOF" {
				peer.Close()
				wantReady = ""
			}
			var stdout bytes.Buffer
			done := make(chan error, 1)
			stopped := errors.New("serve returned")
			go func() {
				done <- serveGUIProxy(ctx, int(in.Fd()), &stdout, func(ctx context.Context) error {
					if stdout.String() != wantReady || (ctx.Err() != nil) != (event == "early EOF") {
						return errors.New("incorrect ready marker or initial context state")
					}
					switch event {
					case "server failure":
						return stopped
					case "signal":
						cancel()
					case "input":
						if _, err := peer.Write([]byte{1}); err != nil {
							return err
						}
					default:
						peer.Close()
					}
					<-ctx.Done()
					return stopped
				})
			}()
			select {
			case err := <-done:
				if err != stopped {
					t.Fatalf("serve result: %v", err)
				}
			case <-time.After(3 * time.Second):
				t.Fatal("serve or stdin watcher did not exit")
			}
		})
	}
}

func TestGUIProxyBrokenOutput(t *testing.T) {
	in, _ := guiPair(t, false)
	reader, stdout := guiPair(t, false)
	reader.Close()
	err := serveGUIProxy(context.Background(), int(in.Fd()), stdout, func(ctx context.Context) error {
		return ctx.Err()
	})
	if !errors.Is(err, context.Canceled) {
		t.Fatalf("expected shutdown after broken stdout, got %v", err)
	}
}
