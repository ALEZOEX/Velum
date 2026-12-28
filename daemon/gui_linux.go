package main

import (
	"context"
	"errors"
	"flag"
	"io"
	"os"
	"os/signal"
	"syscall"

	"golang.org/x/sys/unix"
)

func configureGUIProxy(cfg *daemonConfig, flags *flag.FlagSet, stdin int) error {
	incompatible := cfg.tunAllowed || flags.NArg() != 0
	flags.Visit(func(f *flag.Flag) {
		switch f.Name {
		case "tun", "service", "service-account":
			incompatible = true
		}
	})
	if incompatible {
		return errors.New("--gui-stdin requires console proxy mode")
	}
	if !validGUIInput(stdin) {
		return errors.New("--gui-stdin requires a read pipe or connected stream socket")
	}
	// The desktop session may itself inherit INVOCATION_ID or JOURNAL_STREAM.
	cfg.managedBy = "console"
	return nil
}

func validGUIInput(fd int) bool {
	var stat unix.Stat_t
	if unix.Fstat(fd, &stat) != nil {
		return false
	}
	switch stat.Mode & unix.S_IFMT {
	case unix.S_IFIFO:
		// Holding a write end ourselves would prevent EOF.
		flags, err := unix.FcntlInt(uintptr(fd), unix.F_GETFL, 0)
		return err == nil && flags&(unix.O_ACCMODE|unix.O_PATH) == unix.O_RDONLY
	case unix.S_IFSOCK:
		kind, err := unix.GetsockoptInt(fd, unix.SOL_SOCKET, unix.SO_TYPE)
		_, peerErr := unix.Getpeername(fd)
		return err == nil && kind == unix.SOCK_STREAM && peerErr == nil
	}
	return false
}

// Any input, EOF or error ends the GUI session. Polling also lets us wake a
// blocked watcher on server failure without closing a shared blocking stdin.
func guiInputIdle(stdin int, wake *os.File) bool {
	fds := []unix.PollFd{{Fd: int32(stdin), Events: unix.POLLIN | unix.POLLRDHUP}}
	timeout := 0
	if wake != nil {
		fds = append(fds, unix.PollFd{Fd: int32(wake.Fd()), Events: unix.POLLIN})
		timeout = -1
	}
	for {
		n, err := unix.Poll(fds, timeout)
		if err != unix.EINTR {
			return err == nil && n == 0
		}
	}
}

func runGUIProxy(cfg daemonConfig) error {
	stdin := int(os.Stdin.Fd())
	if err := configureGUIProxy(&cfg, flag.CommandLine, stdin); err != nil {
		return err
	}
	// A disappearing stdout/stderr reader must not bypass daemon cleanup.
	signal.Ignore(syscall.SIGPIPE)
	ctx, cancel := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer cancel()
	if !guiInputIdle(stdin, nil) {
		return nil
	}
	d, err := prepareDaemon(cfg)
	if err != nil {
		return err
	}
	return serveGUIProxy(ctx, stdin, os.Stdout, d.serve)
}

func serveGUIProxy(ctx context.Context, stdin int, stdout io.Writer, serve func(context.Context) error) error {
	ctx, cancel := context.WithCancel(ctx)
	defer cancel()
	wake, stop, err := os.Pipe()
	if err != nil {
		cancel()
		return errors.Join(err, serve(ctx))
	}
	defer wake.Close()
	done := make(chan struct{})
	go func() {
		defer close(done)
		guiInputIdle(stdin, wake)
		cancel()
	}()
	defer func() {
		_ = stop.Close()
		<-done
	}()
	if ctx.Err() != nil || !guiInputIdle(stdin, nil) {
		cancel()
	} else if _, err := io.WriteString(stdout, "Velum GUI proxy ready\n"); err != nil {
		cancel()
	}
	return serve(ctx)
}
