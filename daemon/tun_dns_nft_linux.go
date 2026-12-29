//go:build linux

package main

import (
	"bytes"
	"context"
	"encoding/binary"
	"errors"
	"os"
	"syscall"
	"time"

	"github.com/sagernet/netlink/nl"
	"golang.org/x/sys/unix"
)

// Linux UAPI nf_tables.h. x/sys at the pinned version does not expose
// NFT_TABLE_F_OWNER or NFTA_TABLE_OWNER. Never request NFT_TABLE_F_PERSIST.
// The kernel destroys this table when the last reference to the creating
// netlink socket goes away. There is deliberately no delete-by-name path.
const (
	dnsTableOwnerFlag = 2
	dnsTableOwnerAttr = 7
	dnsNftType        = unix.NFNL_SUBSYS_NFTABLES << 8
)

type dnsFilter struct {
	file  *os.File
	port  uint32
	table string
}

var errDNSReceipt = errors.New("invalid nftables DNS transaction receipt")

func dnsNumber(key uint16, n uint32) []byte {
	return tunAttr(nil, key, binary.BigEndian.AppendUint32(nil, n))
}

func dnsName(key uint16, s string) []byte {
	return tunAttr(nil, key, nl.ZeroTerminated(s))
}

func dnsNest(key uint16, fields ...[]byte) []byte {
	return tunAttr(nil, key|unix.NLA_F_NESTED, bytes.Join(fields, nil))
}

func dnsNftMessage(kind int, flags int, attrs ...[]byte) *nl.NetlinkRequest {
	r := nl.NewNetlinkRequest(dnsNftType|kind, flags)
	r.AddRawData([]byte{unix.NFPROTO_INET, unix.NFNETLINK_V0, 0, 0})
	for _, a := range attrs {
		r.AddRawData(a)
	}
	return r
}

func dnsBatchMark(kind int) []byte {
	r := nl.NewNetlinkRequest(kind, 0)
	r.AddRawData([]byte{unix.AF_UNSPEC, unix.NFNETLINK_V0, 0, unix.NFNL_SUBSYS_NFTABLES})
	return r.Serialize()
}

// Keep the bytes actually sent. A matching sequence alone does not establish
// which message (including its flags and length) the kernel acknowledged.
type dnsPending map[uint32][unix.NLMSG_HDRLEN]byte

func (p dnsPending) encode(r *nl.NetlinkRequest) []byte {
	data := r.Serialize()
	p[r.Seq] = [unix.NLMSG_HDRLEN]byte(data)
	return data
}

func (f *dnsFilter) apply(ctx context.Context, changes []*nl.NetlinkRequest) error {
	data := dnsBatchMark(unix.NFNL_MSG_BATCH_BEGIN)
	pending := make(dnsPending, len(changes))
	for _, r := range changes {
		r.Flags |= unix.NLM_F_ACK
		data = append(data, pending.encode(r)...)
	}
	data = append(data, dnsBatchMark(unix.NFNL_MSG_BATCH_END)...)
	if err := f.exchange(ctx, data, pending); err != nil {
		return err
	}
	// Require an explicit kernel readback even after successful atomic commit.
	query := dnsNftMessage(unix.NFT_MSG_GETTABLE, 0, dnsName(unix.NFTA_TABLE_NAME, f.table))
	return f.exchange(ctx, pending.encode(query), pending)
}

func (f *dnsFilter) exchange(ctx context.Context, request []byte, pending dnsPending) error {
	if err := ctx.Err(); err != nil {
		return err
	}
	fd := int(f.file.Fd())
	if err := unix.Sendto(fd, request, unix.MSG_DONTWAIT, &unix.SockaddrNetlink{Family: unix.AF_NETLINK}); err != nil {
		return err
	}
	deadline := time.Now().Add(2 * time.Second)
	buf := make([]byte, 16384)
	for len(pending) > 0 {
		if err := ctx.Err(); err != nil {
			return err
		}
		if time.Until(deadline) <= 0 {
			return context.DeadlineExceeded
		}
		n, err := unix.Poll([]unix.PollFd{{Fd: int32(fd), Events: unix.POLLIN}}, 100)
		if err == unix.EINTR || err == nil && n == 0 {
			continue
		}
		if err != nil {
			return err
		}
		size, _, flags, from, err := unix.Recvmsg(fd, buf, nil, unix.MSG_DONTWAIT)
		if err == unix.EINTR || err == unix.EAGAIN {
			continue
		}
		if err != nil {
			return err
		}
		who, ok := from.(*unix.SockaddrNetlink)
		if !ok || who.Pid != 0 || who.Groups != 0 || flags&(unix.MSG_TRUNC|unix.MSG_CTRUNC) != 0 {
			return errDNSReceipt
		}
		if err = f.receipt(buf[:size], pending); err != nil {
			return err
		}
	}
	return nil
}

func (f *dnsFilter) receipt(data []byte, pending dnsPending) error {
	msgs, err := syscall.ParseNetlinkMessage(data)
	if err != nil || len(msgs) == 0 {
		return errDNSReceipt
	}
	used := 0
	for _, m := range msgs {
		h := m.Header
		used += (int(h.Len) + 3) &^ 3
		if h.Pid != f.port || h.Flags&(unix.NLM_F_MULTI|unix.NLM_F_DUMP_INTR) != 0 {
			return errDNSReceipt
		}
		expected, ok := pending[h.Seq]
		kind := tunEndian.Uint16(expected[4:])
		switch h.Type {
		case unix.NLMSG_ERROR:
			if len(m.Data) < 4+unix.NLMSG_HDRLEN {
				return errDNSReceipt
			}
			// The kernel can also reject a transaction at a batch marker.
			// Such a failure must never count as a successful change.
			if code := int32(tunEndian.Uint32(m.Data)); code < 0 {
				return syscall.Errno(-code)
			} else if code != 0 || !ok || kind == dnsNftType|unix.NFT_MSG_GETTABLE ||
				!bytes.Equal(m.Data[4:4+unix.NLMSG_HDRLEN], expected[:]) {
				return errDNSReceipt
			}
		case dnsNftType | unix.NFT_MSG_NEWTABLE:
			if !ok || kind != dnsNftType|unix.NFT_MSG_GETTABLE || !f.owns(m.Data) {
				return errDNSReceipt
			}
		default:
			return errDNSReceipt
		}
		delete(pending, h.Seq)
	}
	if used != len(data) {
		return errDNSReceipt
	}
	return nil
}

func (f *dnsFilter) owns(data []byte) bool {
	if len(data) < 4 || data[0] != unix.NFPROTO_INET || data[1] != unix.NFNETLINK_V0 {
		return false
	}
	attrs, err := nl.ParseRouteAttr(data[4:])
	if err != nil {
		return false
	}
	want := map[uint16][]byte{
		unix.NFTA_TABLE_NAME:  nl.ZeroTerminated(f.table),
		unix.NFTA_TABLE_FLAGS: binary.BigEndian.AppendUint32(nil, dnsTableOwnerFlag),
		dnsTableOwnerAttr:     binary.BigEndian.AppendUint32(nil, f.port),
	}
	used := 4
	for _, a := range attrs {
		used += (int(a.Attr.Len) + 3) &^ 3
		key := a.Attr.Type
		if key != unix.NFTA_TABLE_NAME && key != unix.NFTA_TABLE_FLAGS && key != dnsTableOwnerAttr {
			continue
		}
		v, ok := want[key]
		if !ok || !bytes.Equal(a.Value, v) {
			return false
		}
		delete(want, key)
	}
	return used == len(data) && len(want) == 0
}
