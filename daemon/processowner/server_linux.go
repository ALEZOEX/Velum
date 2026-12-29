//go:build linux && !android

package processowner

import (
	"crypto/rand"
	"errors"
	"net"
	"os"
	"strconv"
	"time"

	"golang.org/x/sys/unix"
)

// Serve is an internal systemd socket-activation entry point. The helper is
// not the API daemon and must never read a token or open an Internet socket.
func Serve() error {
	if os.Geteuid() == 0 || os.Getuid() != os.Geteuid() ||
		os.Getenv("LISTEN_PID") != strconv.Itoa(os.Getpid()) || os.Getenv("LISTEN_FDS") != "1" {
		return errors.New("process lookup requires user-mode socket activation")
	}
	if err := unix.Prctl(unix.PR_SET_DUMPABLE, 0, 0, 0, 0); err != nil {
		return err
	}
	header := unix.CapUserHeader{Version: unix.LINUX_CAPABILITY_VERSION_3}
	var caps [2]unix.CapUserData
	if err := unix.Capget(&header, &caps[0]); err != nil {
		return err
	}
	if caps != ([2]unix.CapUserData{}) {
		return errors.New("unexpected process lookup capabilities")
	}
	unix.CloseOnExec(3)
	inherited := os.NewFile(3, "velum-owner.socket")
	if inherited == nil {
		return errors.New("missing process lookup listener")
	}
	l, err := net.FileListener(inherited)
	inherited.Close()
	if err != nil {
		return err
	}
	defer l.Close()
	listener, ok := l.(*net.UnixListener)
	if !ok || l.Addr().Network() != "unixpacket" || l.Addr().String() != socketPath {
		return errors.New("invalid process lookup listener")
	}
	var nonce [8]byte
	if _, err := rand.Read(nonce[:]); err != nil {
		return err
	}
	instance := order.Uint64(nonce[:])
	if instance == 0 {
		return errors.New("invalid process lookup instance")
	}
	// Only the daemon and the core connect. Bound long-lived descriptors
	// even if a stale client keeps a connection open during replacement.
	slots := make(chan struct{}, 16)
	for {
		c, err := listener.AcceptUnix()
		if err != nil {
			return err
		}
		if !rootPeer(c) {
			c.Close()
			continue
		}
		select {
		case slots <- struct{}{}:
			go func() {
				defer func() { <-slots }()
				serveClient(c, uint32(os.Getuid()), instance, Resolve)
			}()
		default:
			c.Close()
		}
	}
}

func serveClient(c *net.UnixConn, uid uint32, instance uint64, resolve func(uint32, uint32, uint32) (Process, error)) {
	defer c.Close()
	var req [requestSize + 1]byte
	var response [maxReply]byte
	copy(response[:], protocol)
	order.PutUint32(response[4:], uid)
	order.PutUint64(response[8:], instance)
	for {
		n, err := c.Read(req[:])
		if err != nil || n != requestSize || string(req[:4]) != protocol {
			return
		}
		inode, pid, fd := order.Uint32(req[4:]), order.Uint32(req[8:]), order.Uint32(req[12:])
		if pid == 0 && fd != 0 || inode == 0 && pid != 0 {
			return
		}
		var result Process
		if inode != 0 {
			result, err = resolve(inode, pid, fd)
			if err != nil || len(result.Path) > maxReply-headerSize {
				result = Process{}
			}
		}
		order.PutUint32(response[16:], result.PID)
		order.PutUint32(response[20:], result.FD)
		size := headerSize + copy(response[headerSize:], result.Path)
		if c.SetWriteDeadline(time.Now().Add(time.Second)) != nil {
			return
		}
		if n, err = c.Write(response[:size]); err != nil || n != size {
			return
		}
	}
}
