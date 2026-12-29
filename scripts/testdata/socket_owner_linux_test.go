//go:build linux && !android

package process

import (
	"context"
	"encoding/binary"
	"errors"
	"net"
	"net/netip"
	"os"
	"syscall"
	"testing"
	"time"

	"golang.org/x/sys/unix"
)

func TestVelumSocketOwnerReadyAfterSchedulingPause(t *testing.T) {
	// A UDP socket bound to loopback is enough for the kernel dump. No
	// packets, peer, scheduling sleeps or privileged port are needed.
	socket, err := net.ListenUDP("udp4", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1)})
	if err != nil {
		t.Fatal(err)
	}
	defer socket.Close()
	src := socket.LocalAddr().(*net.UDPAddr).AddrPort()
	dst := netip.MustParseAddrPort("127.0.0.1:8080")
	request := packSocketDiagRequest(unix.AF_INET, unix.IPPROTO_UDP, src)
	ctx := context.Background()
	// Verify that the kernel has queued a real datagram before simulating
	// the pause. Freeze the remaining budget across the entire multipart dump.
	readQueued := func(owner *socketOwner, remaining time.Duration) error {
		t.Helper()
		fd, err := sendSocketDiag(request)
		if err != nil {
			t.Fatal(err)
		}
		defer unix.Close(fd)
		var header [unix.NLMSG_HDRLEN]byte
		n, _, err := unix.Recvfrom(fd, header[:], unix.MSG_PEEK|unix.MSG_DONTWAIT)
		if err != nil || n != len(header) {
			t.Fatalf("expected queued netlink reply: n=%d err=%v", n, err)
		}
		return owner.receiveDiag(ctx, fd, request, src, dst, func() time.Duration { return remaining })
	}
	var current socketOwner
	if err := readQueued(&current, -diagGrace+time.Nanosecond); err != nil {
		t.Fatalf("complete kernel reply already queued: %v", err)
	}
	if current.inode == 0 || current.uid != uint32(os.Getuid()) {
		t.Fatalf("incorrect owner: %+v", current)
	}
	var expired socketOwner
	if err := readQueued(&expired, -diagGrace); !errors.Is(err, context.DeadlineExceeded) || expired != (socketOwner{}) {
		t.Fatalf("expired queued snapshot: %+v, %v", expired, err)
	}
	var stale socketOwner
	if err := stale.query(ctx, request, src, dst, time.Now().Add(-time.Second)); !errors.Is(err, context.DeadlineExceeded) || stale.inode != 0 {
		t.Fatalf("stale snapshot: %+v, %v", stale, err)
	}
}

func diagEntry(src, dst string, state byte, inode uint32) syscall.NetlinkMessage {
	from, to := netip.MustParseAddrPort(src), netip.MustParseAddrPort(dst)
	data := make([]byte, 72)
	data[0], data[1] = unix.AF_INET, state
	if from.Addr().Is6() {
		data[0] = unix.AF_INET6
	}
	binary.BigEndian.PutUint16(data[4:], from.Port())
	binary.BigEndian.PutUint16(data[6:], to.Port())
	copy(data[8:24], from.Addr().AsSlice())
	copy(data[24:40], to.Addr().AsSlice())
	nativeEndian.PutUint32(data[68:], inode)
	return syscall.NetlinkMessage{Header: syscall.NlMsghdr{Type: unix.SOCK_DIAG_BY_FAMILY}, Data: data}
}

func TestVelumSocketOwnerRejectsUnrelatedUsers(t *testing.T) {
	for _, expected := range []string{"", "0", "1000", "01001"} {
		t.Setenv("VELUM_OWNER_UID", expected)
		if path, valid, err := resolveOwner(context.Background(), 1, 1001); !errors.Is(err, os.ErrPermission) || valid != nil || path != "" {
			t.Fatal("untrusted socket owner accepted")
		}
		leased, valid := LeaseUDP(context.Background(), [2]uint64{1, 1001})
		if valid != nil || UDPProcessInfo(leased).ProcessPath != "" {
			t.Fatal("lease must not silently fall back to another UID")
		}
	}
}

func TestVelumSocketOwner(t *testing.T) {
	const (
		src = "192.0.2.1:38007"
		dst = "198.51.100.10:443"
		syn = unix.BPF_TCP_SYN_SENT
	)
	client, remote := netip.MustParseAddrPort(src), netip.MustParseAddrPort(dst)
	ctx, cancel := context.WithCancel(context.Background())
	cancel()
	if _, _, err := findSocketOwner(ctx, "tcp", client, remote); !errors.Is(err, context.Canceled) {
		t.Fatalf("cancelled lookup: %v", err)
	}
	for _, tc := range []struct {
		name string
		msg  syscall.NetlinkMessage
		want uint32
	}{
		{"connecting", diagEntry(src, dst, syn, 31), 31},
		{"wrong source", diagEntry("192.0.2.2:38007", dst, syn, 59), 0},
		{"wrong source port", diagEntry("192.0.2.1:38008", dst, syn, 59), 0},
		{"wrong peer", diagEntry(src, "198.51.100.11:443", syn, 59), 0},
		{"wrong peer port", diagEntry(src, "198.51.100.10:8443", syn, 59), 0},
		{"closed", diagEntry(src, dst, unix.BPF_TCP_TIME_WAIT, 59), 0},
		{"no inode", diagEntry(src, dst, syn, 0), 0},
		{"mapped", diagEntry("[::ffff:192.0.2.1]:38007", "[::ffff:198.51.100.10]:443", syn, 61), 61},
	} {
		t.Run(tc.name, func(t *testing.T) {
			var own socketOwner
			done, err := own.consume([]syscall.NetlinkMessage{tc.msg}, unix.IPPROTO_TCP, client, remote)
			if err != nil || !done || own != (socketOwner{tc.want, 0}) {
				t.Fatalf("owner=%+v done=%t err=%v", own, done, err)
			}
		})
	}
}

func TestVelumSocketOwnerUDPDump(t *testing.T) {
	const src, dst = "[2001:db8::1]:35004", "[2001:db8:1::1]:53"
	a, b := netip.MustParseAddrPort(src), netip.MustParseAddrPort(dst)
	var owner socketOwner
	read := func(msgs ...syscall.NetlinkMessage) (bool, error) {
		return owner.consume(msgs, unix.IPPROTO_UDP, a, b)
	}
	other := diagEntry("[2001:db8::2]:35004", dst, 1, 50)
	match := diagEntry("[::]:35004", "[::]:0", 7, 81)
	nativeEndian.PutUint32(match.Data[64:], 1002)
	end := syscall.NetlinkMessage{Header: syscall.NlMsghdr{Type: unix.NLMSG_DONE}}
	if done, err := read(other); done || err != nil || owner.inode != 0 {
		t.Fatalf("first datagram: %v %v %v", owner, done, err)
	}
	if done, err := read(match, end); !done || err != nil || owner != (socketOwner{81, 1002}) {
		t.Fatalf("second datagram: %v %v %v", owner, done, err)
	}
	for _, tc := range []struct {
		name string
		msg  syscall.NetlinkMessage
	}{
		{"conflicting owner", diagEntry(src, dst, 1, 82)},
		{"connected sender with overridden destination", diagEntry(src, "[2001:db8:1::2]:53", 1, 50)},
		{"short", syscall.NetlinkMessage{Header: match.Header, Data: match.Data[:71]}},
		{"interrupted", syscall.NetlinkMessage{Header: syscall.NlMsghdr{Flags: unix.NLM_F_DUMP_INTR, Type: unix.NLMSG_DONE}}},
		{"kernel error", syscall.NetlinkMessage{Header: syscall.NlMsghdr{Type: unix.NLMSG_ERROR}}},
		{"partial", syscall.NetlinkMessage{Header: end.Header, Data: []byte{1, 0, 0, 0}}},
	} {
		t.Run(tc.name, func(t *testing.T) {
			owner = socketOwner{}
			if done, err := read(match); done || err != nil {
				t.Fatalf("first part: %v %v", done, err)
			}
			if done, err := read(tc.msg); done || err == nil {
				t.Fatalf("accepted partial result: %v", owner)
			}
		})
	}
}

func TestVelumSocketOwnerWildcardUDP(t *testing.T) {
	a, b := netip.MustParseAddrPort("192.0.2.1:53001"), netip.MustParseAddrPort("198.51.100.1:53")
	for _, tc := range []struct {
		name string
		only byte
		want uint32
	}{
		{"dual stack", 0, 42},
		{"IPv6 only", 1, 0},
	} {
		t.Run(tc.name, func(t *testing.T) {
			msg := diagEntry("[::]:53001", "[::]:0", 7, 42)
			var owner socketOwner
			read := func() error {
				_, err := owner.consume([]syscall.NetlinkMessage{msg}, unix.IPPROTO_UDP, a, b)
				return err
			}
			if err := read(); err == nil {
				t.Fatal("missing IPV6_V6ONLY accepted")
			}
			attrs := make([]byte, 8)
			nativeEndian.PutUint16(attrs, 5)
			nativeEndian.PutUint16(attrs[2:], 11)
			attrs[4] = tc.only
			msg.Data = append(msg.Data, attrs...)
			if err := read(); err != nil || owner.inode != tc.want {
				t.Fatalf("owner=%v, err=%v", owner, err)
			}
		})
	}
}
