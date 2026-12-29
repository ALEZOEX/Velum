//go:build linux && !android

package process

import (
	"context"
	"net/netip"
	"os"
	"syscall"

	"github.com/sagernet/sing-box/common/process/processowner"
)

type udpLease struct {
	fd, socket, exe, path string
}

// Keep inet_diag in the original network namespace. A system service cannot
// read another UID's procfs links with its restricted capabilities. Never
// fall back to a privileged scan when a configured owner is unavailable.
func resolveOwner(ctx context.Context, inode, uid uint32) (string, func() bool, error) {
	if value, configured := os.LookupEnv("VELUM_OWNER_UID"); configured {
		if expected, ok := processowner.ParseUID(value); !ok || expected != uid {
			return "", nil, os.ErrPermission
		}
		lease, err := processowner.Lookup(ctx, uid, inode)
		if err != nil {
			return "", nil, err
		}
		return lease.Path, lease.Valid, nil
	}
	var lease udpLease
	path, err := resolveProcessNameByProcSearch(inode, uid, &lease)
	if err != nil {
		return "", nil, err
	}
	if !processowner.ValidPath(path) {
		return "", nil, os.ErrInvalid
	}
	return path, lease.valid, nil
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

// UDPSocketID is sampled once per guarded datagram. The original socket may
// still exist alongside a second socket using SO_REUSEADDR or SO_REUSEPORT.
// The pair is an opaque cache key. Inode zero is never a valid owner.
func UDPSocketID(ctx context.Context, src, dst netip.AddrPort) [2]uint64 {
	inode, uid, err := findSocketOwner(ctx, "udp", src, dst)
	if err != nil || inode == 0 {
		return [2]uint64{}
	}
	return [2]uint64{uint64(inode), uint64(uid)}
}

// Walk /proc only for a new session. An unknown owner has an
// explicit empty path so matchRule cannot retry against a later port owner.
// The existing Linux TUN rules decide whether that packet must be rejected.
func LeaseUDP(ctx context.Context, owner [2]uint64) (context.Context, func() bool) {
	info := &Info{UserId: -1}
	var valid func() bool
	inode, uid := uint32(owner[0]), uint32(owner[1])
	if inode != 0 {
		info.UserId = int32(uid)
		if path, check, err := resolveOwner(ctx, inode, uid); err == nil {
			info.ProcessPath = path
			valid = check
		}
	}
	return context.WithValue(ctx, udpOwnerKey{}, info), valid
}

func UDPProcessInfo(ctx context.Context) *Info {
	info, _ := ctx.Value(udpOwnerKey{}).(*Info)
	return info
}
