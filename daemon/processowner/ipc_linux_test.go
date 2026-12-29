//go:build linux && !android

package processowner

import (
	"context"
	"net"
	"os"
	"strconv"
	"strings"
	"sync"
	"testing"
	"time"
)

func TestValidPath(t *testing.T) {
	for _, path := range []string{"", "game", "/opt/../game", "/opt/game\x00", "/opt/game (deleted)"} {
		if ValidPath(path) {
			t.Errorf("unsafe executable path accepted: %q", path)
		}
	}
	if !ValidPath("/home/games/Space Quest (preview)") {
		t.Fatal("valid path with spaces rejected")
	}
}

func TestLookupUserAndActivation(t *testing.T) {
	for _, s := range []string{"", "0", "-1", "010", "65535", "4294967295", "123 4", "+10", "4294967296"} {
		if _, ok := ParseUID(s); ok {
			t.Errorf("accepted %q", s)
		}
	}
	if uid, ok := ParseUID("12345"); !ok || uid != 12345 {
		t.Fatal(uid, ok)
	}
	t.Setenv("LISTEN_PID", strconv.Itoa(os.Getpid()+1))
	t.Setenv("LISTEN_FDS", "1")
	if Serve() == nil {
		t.Fatal("accepted foreign socket activation")
	}
}

func testPool(t *testing.T, instance uint64, resolve func(uint32, uint32, uint32) (Process, error)) pool {
	t.Helper()
	addr := &net.UnixAddr{Name: t.TempDir() + "/test", Net: "unixpacket"}
	l, err := net.ListenUnix("unixpacket", addr)
	if err != nil {
		t.Fatal(err)
	}
	var wg sync.WaitGroup
	wg.Add(1)
	go func() {
		defer wg.Done()
		for {
			conn, err := l.AcceptUnix()
			if err != nil {
				return
			}
			wg.Add(1)
			go func() { defer wg.Done(); serveClient(conn, 1000, instance, resolve) }()
		}
	}()
	p := newPool(func(ctx context.Context) (*net.UnixConn, error) {
		c, err := (&net.Dialer{}).DialContext(ctx, "unixpacket", addr.String())
		if err != nil {
			return nil, err
		}
		return c.(*net.UnixConn), nil
	})
	t.Cleanup(func() {
		l.Close()
		for range cap(p.slots) {
			if c := <-p.slots; c != nil {
				c.Close()
			}
		}
		wg.Wait()
	})
	return p
}

func TestSocketLookupAndRevalidation(t *testing.T) {
	pid := uint32(78)
	want := Process{pid, 9, "/home/game user/bin/App"}
	resolve := func(inode, p, f uint32) (Process, error) {
		if inode != 72 || (p != 0 || f != 0) && (p != pid || f != 9) {
			return Process{}, errUnknown
		}
		return want, nil
	}
	p := testPool(t, 22, resolve)
	ctx := context.Background()
	if _, err := p.query(ctx, 1000, 0, Process{}); err != nil {
		t.Fatal(err)
	}
	got, err := p.query(ctx, 1000, 72, Process{})
	if err != nil || got.Process != want || !got.validWith(p) {
		t.Fatal(got, err)
	}
	for _, edit := range []func(*Lease){
		func(l *Lease) { l.uid++ }, func(l *Lease) { l.inode++ }, func(l *Lease) { l.PID++ },
		func(l *Lease) { l.FD++ }, func(l *Lease) { l.Path += "-other" },
	} {
		copy := got
		edit(&copy)
		if copy.validWith(p) {
			t.Fatalf("accepted stale lease %+v", copy)
		}
	}
	if got.validWith(testPool(t, 23, resolve)) {
		t.Fatal("accepted previous helper incarnation")
	}
	if _, err := p.query(ctx, 1001, 72, Process{}); err == nil {
		t.Fatal("accepted wrong uid")
	}
	if _, err := p.query(ctx, 1000, 73, Process{}); err == nil {
		t.Fatal("unexpected success for unknown owner")
	}
}

func TestNoReassignmentUnderConcurrentLookups(t *testing.T) {
	p := testPool(t, 31, func(n, pid, fd uint32) (Process, error) {
		return Process{n, n + 1, "/test/" + decimal(n)}, nil
	})
	var wg sync.WaitGroup
	for i := range 32 {
		wg.Add(1)
		go func() {
			defer wg.Done()
			n := uint32(i + 1)
			got, err := p.query(context.Background(), 1000, n, Process{})
			if err != nil || got.PID != n || got.Path != "/test/"+decimal(n) {
				t.Errorf("lookup %d: %+v, %v", n, got, err)
			}
		}()
	}
	wg.Wait()
}

func TestInvalidReplies(t *testing.T) {
	good := make([]byte, headerSize)
	copy(good, protocol)
	order.PutUint32(good[4:], 1000)
	order.PutUint64(good[8:], 5)
	order.PutUint32(good[16:], 102)
	for _, name := range []string{"", "relpath", "/home/../sh", "/tmp/gone (deleted)", "/app\x00", "/" + strings.Repeat("x", maxReply)} {
		b := append(good, name...)
		if _, err := parseReply(b, 1000, 72, Process{}); err == nil {
			t.Fatal("unexpected path accepted")
		}
	}
	for _, b := range [][]byte{good[:headerSize-1], []byte("VOP0"), make([]byte, maxReply+1)} {
		if _, err := parseReply(b, 1000, 72, Process{}); err == nil {
			t.Fatal("unexpected response accepted")
		}
	}
}

func TestTimeoutDoesNotConsumeNextReply(t *testing.T) {
	blocked := make(chan struct{})
	started := make(chan struct{})
	p := testPool(t, 21, func(n, pid, fd uint32) (Process, error) {
		if n == 55 {
			close(started)
			<-blocked
		}
		return Process{n, 3, "/test/app"}, nil
	})
	defer close(blocked)
	failed := make(chan error, 1)
	go func() { _, err := p.query(context.Background(), 1000, 55, Process{}); failed <- err }()
	select {
	case <-started:
	case <-time.After(5 * time.Second):
		t.Fatal("missing lookup")
	}
	select {
	case err := <-failed:
		if err == nil {
			t.Fatal("blocked request succeeded")
		}
	case <-time.After(5 * time.Second):
		t.Fatal("missing deadline")
	}
	for i := range 6 {
		n := uint32(80 + i)
		if r, err := p.query(context.Background(), 1000, n, Process{}); err != nil || r.PID != n {
			t.Fatal(err, r)
		}
	}
}
