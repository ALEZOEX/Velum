//go:build linux && !android

// Compiled only inside Velum's verified, private copy of sing-box/common/process.
package process

import (
	"context"
	"encoding/binary"
	"errors"
	"net/netip"
	"os"
	"syscall"
	"time"

	"github.com/sagernet/sing/common/buf"
	"golang.org/x/sys/unix"
)

// A source port alone can identify several processes. For TCP query the exact
// tuple (including connections still in SYN_SENT). UDP sendto can legitimately
// have no peer, so inspect the complete port dump and refuse ambiguous owners.
type socketOwner struct {
	inode, uid uint32
}

// Keep the blocking budget shared by the two address families. Under a CPU
// quota the caller can be descheduled for a whole period with a full reply
// already in the receive queue. Allow a non-blocking drain across one such
// pause, but reject an old snapshot even if its final message is now ready.
const (
	diagWait  = 50 * time.Millisecond
	diagGrace = 100 * time.Millisecond
)

func findSocketOwner(ctx context.Context, network string, src, dst netip.AddrPort) (uint32, uint32, error) {
	src = netip.AddrPortFrom(src.Addr().Unmap(), src.Port())
	dst = netip.AddrPortFrom(dst.Addr().Unmap(), dst.Port())
	if !src.IsValid() || src.Port() == 0 || src.Addr().IsUnspecified() {
		return 0, 0, os.ErrInvalid
	}
	var protocol byte
	families := []byte{unix.AF_INET6}
	switch network {
	case "tcp":
		if !dst.IsValid() || dst.Port() == 0 || dst.Addr().IsUnspecified() || src.Addr().BitLen() != dst.Addr().BitLen() {
			return 0, 0, os.ErrInvalid
		}
		protocol = unix.IPPROTO_TCP
		if src.Addr().Is4() {
			families = []byte{unix.AF_INET}
		}
	case "udp":
		protocol = unix.IPPROTO_UDP
		if src.Addr().Is4() {
			// A dual-stack socket can send IPv4 even if no AF_INET socket owns it.
			families = []byte{unix.AF_INET, unix.AF_INET6}
		}
	default:
		return 0, 0, os.ErrInvalid
	}
	deadline := time.Now().Add(diagWait)
	var owner socketOwner
	for _, family := range families {
		req := packSocketDiagRequest(family, protocol, src)
		if protocol == unix.IPPROTO_TCP {
			nativeEndian.PutUint16(req[6:8], unix.NLM_F_REQUEST)
			binary.BigEndian.PutUint16(req[26:28], dst.Port())
			copy(req[44:60], dst.Addr().AsSlice())
		}
		if err := owner.query(ctx, req, src, dst, deadline); err != nil {
			return 0, 0, err
		}
	}
	if owner.inode == 0 {
		return 0, 0, os.ErrNotExist
	}
	return owner.inode, owner.uid, nil
}

func (o *socketOwner) query(ctx context.Context, request []byte, src, dst netip.AddrPort, deadline time.Time) error {
	if err := ctx.Err(); err != nil {
		return err
	}
	if time.Until(deadline) <= -diagGrace {
		return context.DeadlineExceeded
	}
	fd, err := sendSocketDiag(request)
	if err != nil {
		return err
	}
	defer unix.Close(fd)
	return o.receiveDiag(ctx, fd, request, src, dst, func() time.Duration {
		return time.Until(deadline)
	})
}

func sendSocketDiag(request []byte) (int, error) {
	fd, err := unix.Socket(unix.AF_NETLINK, unix.SOCK_DGRAM|unix.SOCK_CLOEXEC, unix.NETLINK_INET_DIAG)
	if err != nil {
		return -1, err
	}
	if err := unix.Sendto(fd, request, unix.MSG_DONTWAIT, &unix.SockaddrNetlink{Family: unix.AF_NETLINK}); err != nil {
		unix.Close(fd)
		return -1, err
	}
	return fd, nil
}

func (o *socketOwner) receiveDiag(ctx context.Context, fd int, request []byte, src, dst netip.AddrPort, remaining func() time.Duration) error {
	b := buf.New()
	defer b.Release()
	for {
		if err := ctx.Err(); err != nil {
			return err
		}
		space := b.FreeBytes()
		n, _, flags, from, err := unix.Recvmsg(fd, space, nil, unix.MSG_DONTWAIT)
		if err == unix.EAGAIN {
			left := remaining()
			if left <= 0 {
				return context.DeadlineExceeded
			}
			timeout := unix.NsecToTimeval(left.Nanoseconds())
			if err := unix.SetsockoptTimeval(fd, unix.SOL_SOCKET, unix.SO_RCVTIMEO, &timeout); err != nil {
				return err
			}
			n, _, flags, from, err = unix.Recvmsg(fd, space, nil, 0)
		}
		if err != nil {
			return err
		}
		if err := ctx.Err(); err != nil {
			return err
		}
		if remaining() <= -diagGrace {
			return context.DeadlineExceeded
		}
		sender, ok := from.(*unix.SockaddrNetlink)
		if !ok || sender.Pid != 0 || flags&unix.MSG_TRUNC != 0 || n < unix.NLMSG_HDRLEN {
			return os.ErrInvalid
		}
		msgs, err := syscall.ParseNetlinkMessage(space[:n])
		if err != nil {
			return err
		}
		done, err := o.consume(msgs, request[17], src, dst)
		if done || err != nil {
			return err
		}
	}
}

// inet_diag_msg uses network order for the addresses and ports, native order
// for the uid and inode. No candidate can be used until the dump is complete.
func (o *socketOwner) consume(msgs []syscall.NetlinkMessage, proto byte, src, dst netip.AddrPort) (bool, error) {
	if len(msgs) == 0 || (proto == unix.IPPROTO_TCP && len(msgs) != 1) {
		return false, os.ErrInvalid
	}
	for i := range msgs {
		m := &msgs[i]
		d := m.Data
		if m.Header.Flags&unix.NLM_F_DUMP_INTR != 0 {
			return false, unix.EINTR
		}
		switch m.Header.Type {
		case unix.NLMSG_DONE:
			if i != len(msgs)-1 || (len(d) != 0 && (len(d) < 4 || nativeEndian.Uint32(d) != 0)) {
				return false, os.ErrInvalid
			}
			return true, nil
		case unix.SOCK_DIAG_BY_FAMILY:
			if len(d) < 72 {
				return false, os.ErrInvalid
			}
		default:
			return false, errors.New("incomplete socket owner response")
		}
		var local, peer netip.Addr
		switch d[0] {
		case unix.AF_INET:
			local = netip.AddrFrom4([4]byte(d[8:12]))
			peer = netip.AddrFrom4([4]byte(d[24:28]))
		case unix.AF_INET6:
			local = netip.AddrFrom16([16]byte(d[8:24])).Unmap()
			peer = netip.AddrFrom16([16]byte(d[24:40])).Unmap()
		default:
			return false, os.ErrInvalid
		}
		sport, dport := binary.BigEndian.Uint16(d[4:6]), binary.BigEndian.Uint16(d[6:8])
		unconnected := proto == unix.IPPROTO_UDP && peer.IsUnspecified() && dport == 0
		wildcard := proto == unix.IPPROTO_UDP && local.IsUnspecified()
		inode, uid := unpackSocketDiagResponse(m)
		if inode == 0 || sport != src.Port() || (!wildcard && local != src.Addr()) ||
			(proto == unix.IPPROTO_TCP && (d[1] == unix.BPF_TCP_TIME_WAIT || d[1] == unix.BPF_TCP_LISTEN)) {
			continue
		}
		if wildcard && local.Is6() && src.Addr().Is4() {
			dual, err := allowsMappedIPv4(d[72:])
			if err != nil {
				return false, err
			}
			if !dual {
				continue
			}
		}
		if !unconnected && (peer != dst.Addr() || dport != dst.Port()) {
			// A connected UDP socket can still use sendto with a different
			// destination. Never assign its packet to another wildcard owner.
			if proto == unix.IPPROTO_UDP {
				return false, errors.New("undetermined UDP peer")
			}
			continue
		}
		candidate := socketOwner{inode, uid}
		if o.inode != 0 && *o != candidate {
			return false, errors.New("velum: ambiguous socket owner")
		}
		*o = candidate
	}
	return proto == unix.IPPROTO_TCP, nil
}

// For wildcard IPv6 datagram sockets Linux reports INET_DIAG_SKV6ONLY.
// Without it the socket may be unrelated to an IPv4 packet on the same port.
func allowsMappedIPv4(attrs []byte) (bool, error) {
	const inetDiagSKV6Only = 11
	for len(attrs) >= 4 {
		size := int(nativeEndian.Uint16(attrs))
		padded := (size + 3) &^ 3
		if size < 4 || padded > len(attrs) {
			break
		}
		if nativeEndian.Uint16(attrs[2:]) == inetDiagSKV6Only {
			if size != 5 || attrs[4] > 1 {
				break
			}
			return attrs[4] == 0, nil
		}
		attrs = attrs[padded:]
	}
	return false, os.ErrInvalid
}
