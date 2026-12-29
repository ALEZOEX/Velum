//go:build linux && !android

package processowner

import (
	"context"
	"net"
	"os"
	"path/filepath"
	"strings"
	"syscall"
	"time"
)

// A lease retains no procfs path or file descriptor in the core. Revalidate
// it with the same helper instance, after inet_diag has rechecked the tuple.
type Lease struct {
	Process
	uid, inode uint32
	instance   uint64
}

func (l Lease) Valid() bool {
	return l.validWith(system)
}

func (l Lease) validWith(p pool) bool {
	if l.PID == 0 || l.inode == 0 {
		return false
	}
	fresh, err := p.query(context.Background(), l.uid, l.inode, l.Process)
	return err == nil && fresh == l
}

func Lookup(ctx context.Context, uid, inode uint32) (Lease, error) {
	if inode == 0 {
		return Lease{}, errUnknown
	}
	return system.query(ctx, uid, inode, Process{})
}

func Check(ctx context.Context, uid uint32) error {
	_, err := system.query(ctx, uid, 0, Process{})
	return err
}

// Limit concurrent scans and queues. Socket writes, reads and the wait for
// an idle slot share a single deadline. There is no unbounded retry loop.
type pool struct {
	slots chan *net.UnixConn
	dial  func(context.Context) (*net.UnixConn, error)
}

func newPool(dial func(context.Context) (*net.UnixConn, error)) pool {
	slots := make(chan *net.UnixConn, 4)
	for range cap(slots) {
		slots <- nil
	}
	return pool{slots, dial}
}

var system = newPool(dialSystem)

func dialSystem(ctx context.Context) (*net.UnixConn, error) {
	for _, name := range []string{filepath.Dir(socketPath), socketPath} {
		s, err := os.Lstat(name)
		if err != nil || s.Sys().(*syscall.Stat_t).Uid != 0 || s.Mode().Perm()&0077 != 0 ||
			(name == socketPath && s.Mode().Type() != os.ModeSocket) ||
			(name != socketPath && !s.IsDir()) {
			return nil, errUnknown
		}
	}
	c, err := (&net.Dialer{}).DialContext(ctx, "unixpacket", socketPath)
	if err != nil {
		return nil, err
	}
	conn := c.(*net.UnixConn)
	if !rootPeer(conn) {
		c.Close()
		return nil, errUnknown
	}
	return conn, nil
}

func (p pool) query(parent context.Context, uid, inode uint32, prior Process) (Lease, error) {
	if uid == 0 || parent.Err() != nil {
		return Lease{}, errUnknown
	}
	timeout := 350 * time.Millisecond
	if inode == 0 {
		timeout = 2 * time.Second
	} else if prior.PID != 0 {
		timeout = 100 * time.Millisecond
	}
	ctx, cancel := context.WithTimeout(parent, timeout)
	defer cancel()
	var c *net.UnixConn
	select {
	case c = <-p.slots:
	case <-ctx.Done():
		return Lease{}, ctx.Err()
	}
	defer func() { p.slots <- c }()
	var req [requestSize]byte
	copy(req[:], protocol)
	order.PutUint32(req[4:], inode)
	order.PutUint32(req[8:], prior.PID)
	order.PutUint32(req[12:], prior.FD)
	// A connection can have gone stale during a service restart. A lookup
	// is read-only, so retry once only on a broken pooled connection.
	cached := c != nil
	for {
		if ctx.Err() != nil {
			return Lease{}, ctx.Err()
		}
		if c == nil {
			var err error
			c, err = p.dial(ctx)
			if err != nil {
				return Lease{}, err
			}
		}
		deadline, _ := ctx.Deadline()
		var reply [maxReply + 1]byte
		if c.SetDeadline(deadline) == nil {
			if n, err := c.Write(req[:]); err == nil && n == len(req) {
				if n, err = c.Read(reply[:]); err == nil && ctx.Err() == nil {
					return parseReply(reply[:n], uid, inode, prior)
				}
			}
		}
		c.Close()
		c = nil
		if !cached {
			return Lease{}, errUnknown
		}
		cached = false
	}
}

// ValidPath is shared by the standalone core and the service client. A
// removed executable would otherwise miss an exact process rule while
// satisfying the guard for a known process on a later direct route.
func ValidPath(path string) bool {
	return filepath.IsAbs(path) && !strings.ContainsRune(path, 0) &&
		filepath.Clean(path) == path && !strings.HasSuffix(path, " (deleted)")
}

func parseReply(b []byte, uid, inode uint32, prior Process) (Lease, error) {
	if len(b) < headerSize || len(b) > maxReply || string(b[:4]) != protocol ||
		order.Uint32(b[4:]) != uid || order.Uint64(b[8:]) == 0 {
		return Lease{}, errUnknown
	}
	result := Process{PID: order.Uint32(b[16:]), FD: order.Uint32(b[20:]), Path: string(b[headerSize:])}
	if inode == 0 && result == (Process{}) {
		return Lease{}, nil
	}
	if inode == 0 || result.PID == 0 || !ValidPath(result.Path) ||
		(prior.PID != 0 && result != prior) {
		return Lease{}, errUnknown
	}
	return Lease{result, uid, inode, order.Uint64(b[8:])}, nil
}
