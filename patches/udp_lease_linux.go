//go:build linux && !android

package process

import (
	"context"
	"net/netip"
	"syscall"
)

type udpLease struct {
	fd, socket, exe, path string
}

// A cache hit must still belong to the same descriptor and executable.
// Keep both reads bounded, including when a link grows after classification.
func (l *udpLease) valid() bool {
	var buf [syscall.PathMax]byte
	n, err := syscall.Readlink(l.fd, buf[:])
	if err != nil || n == len(buf) || string(buf[:n]) != l.socket {
		return false
	}
	n, err = syscall.Readlink(l.exe, buf[:])
	return err == nil && n < len(buf) && string(buf[:n]) == l.path
}

type udpOwnerKey struct{}

// Resolve once for the route and its cache validator. An unknown owner has an
// explicit empty path so matchRule cannot retry against a later port owner.
// The existing Linux TUN rules decide whether that packet must be rejected.
func LeaseUDP(ctx context.Context, src, dst netip.AddrPort) (context.Context, func() bool) {
	info := &Info{UserId: -1}
	var valid func() bool
	if inode, uid, err := findSocketOwner(ctx, "udp", src, dst); err == nil {
		info.UserId = int32(uid)
		var lease udpLease
		if path, err := resolveProcessNameByProcSearch(inode, uid, &lease); err == nil {
			info.ProcessPath = path
			valid = lease.valid
		}
	}
	return context.WithValue(ctx, udpOwnerKey{}, info), valid
}

func UDPProcessInfo(ctx context.Context) *Info {
	info, _ := ctx.Value(udpOwnerKey{}).(*Info)
	return info
}
