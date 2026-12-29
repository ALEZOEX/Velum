//go:build linux && !android

// Package processowner lets the desktop user's unprivileged process resolve
// a socket already identified by the Linux TUN core's inet_diag query.
// wire_linux.go and client_linux.go are also built into the pinned core.
package processowner

import (
	"encoding/binary"
	"errors"
	"net"
	"strconv"

	"golang.org/x/sys/unix"
)

const (
	socketPath  = "/run/velum-owner/lookup.sock"
	protocol    = "VOP1"
	requestSize = 16 // protocol, socket inode, PID and FD hint
	headerSize  = 24 // protocol, uid, helper incarnation, PID, FD
	maxReply    = headerSize + unix.PathMax - 1
)

var errUnknown = errors.New("socket owner unavailable or ambiguous")
var order = binary.LittleEndian

type Process struct {
	PID, FD uint32
	Path    string
}

func ParseUID(value string) (uint32, bool) {
	n, err := strconv.ParseUint(value, 10, 32)
	return uint32(n), err == nil && n > 0 && n != 65535 && n < 1<<32-1 && strconv.FormatUint(n, 10) == value
}

// The listener is created by PID 1 and is not writable by the lookup
// service. Only a privileged process can connect to it. Validate both ends.
func rootPeer(c *net.UnixConn) bool {
	raw, err := c.SyscallConn()
	if err != nil {
		return false
	}
	var peer *unix.Ucred
	err = raw.Control(func(fd uintptr) {
		peer, _ = unix.GetsockoptUcred(int(fd), unix.SOL_SOCKET, unix.SO_PEERCRED)
	})
	return err == nil && peer != nil && peer.Uid == 0 && peer.Pid > 0
}
