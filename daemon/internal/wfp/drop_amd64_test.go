package wfp

import (
	"encoding/binary"
	"net/netip"
	"testing"
	"unsafe"
)

// Win64 FWPM_NET_EVENT0. The anonymous address unions have UINT32
// alignment. The union at the end is dereferenced only for CLASSIFY_DROP.
type netEvent0 struct {
	stamp          uint64
	flags, version uint32
	protocol       byte
	_              [3]byte
	local, remote  [16]byte
	source, target uint16
	scope          uint32
	app            byteBlob
	user           unsafe.Pointer
	kind           uint32
	drop           *classifyDrop0
}

type classifyDrop0 struct {
	filterID uint64
	layerID  uint16
}

const (
	protocolTCP = 6
	protocolUDP = 17
)

type dropKey struct {
	since    uint64
	filterID uint64
	protocol byte
	addr     netip.Addr
	src, dst uint16
}

func (key dropKey) matches(e *netEvent0) bool {
	const (
		classifyDrop = 3
		required     = 0x11f // IP version, protocol, both addresses and both ports.
	)
	if e == nil || e.kind != classifyDrop || e.drop == nil || e.flags&required != required ||
		key.filterID == 0 || e.drop.filterID != key.filterID || key.since == 0 || e.stamp < key.since ||
		(key.protocol != protocolTCP && key.protocol != protocolUDP) ||
		e.protocol != key.protocol || key.src == 0 || key.dst == 0 || key.src == key.dst ||
		e.source != key.src || e.target != key.dst || !key.addr.IsLoopback() {
		return false
	}
	if key.addr.Is4() {
		ip := key.addr.As4()
		want := binary.BigEndian.Uint32(ip[:])
		return e.version == 0 && binary.LittleEndian.Uint32(e.local[:]) == want &&
			binary.LittleEndian.Uint32(e.remote[:]) == want
	}
	return e.version == 1 && e.local == key.addr.As16() && e.remote == key.addr.As16()
}

func TestClassifyDropProof(t *testing.T) {
	var ev netEvent0
	if unsafe.Sizeof(ev) != 104 || unsafe.Offsetof(ev.local) != 20 ||
		unsafe.Offsetof(ev.source) != 52 || unsafe.Offsetof(ev.app) != 64 ||
		unsafe.Offsetof(ev.kind) != 88 || unsafe.Offsetof(ev.drop) != 96 {
		t.Fatal("bad Win64 FWPM_NET_EVENT0 layout")
	}
	for _, addr := range []string{"127.0.0.1", "::1"} {
		key := dropKey{55, 181, protocolUDP, netip.MustParseAddr(addr), 50001, 50002}
		ev = netEvent0{stamp: 56, flags: 0x11f, protocol: 17, source: key.src, target: key.dst,
			kind: 3, drop: &classifyDrop0{filterID: 181}}
		if key.addr.Is4() {
			ev.local = [16]byte{1, 0, 0, 127}
		} else {
			ev.version = 1
			ev.local = key.addr.As16()
		}
		ev.remote = ev.local
		if !key.matches(&ev) {
			t.Fatalf("expected same filter and UDP pair for %s", addr)
		}
		tcp := key
		tcp.protocol = protocolTCP
		if tcp.matches(&ev) {
			t.Fatalf("UDP event accepted for a TCP stream on %s", addr)
		}
		ev.protocol = protocolTCP
		if !tcp.matches(&ev) {
			t.Fatalf("expected same filter and TCP pair for %s", addr)
		}
		tcp.since = 0
		if tcp.matches(&ev) {
			t.Fatalf("TCP accepted without a send time for %s", addr)
		}
		ev.protocol = protocolUDP
		for i, change := range []func(*netEvent0){
			func(e *netEvent0) { e.stamp = 53 }, func(e *netEvent0) { e.flags &^= 2 },
			func(e *netEvent0) { e.protocol = 6 }, func(e *netEvent0) { e.source++ },
			func(e *netEvent0) { e.target++ }, func(e *netEvent0) { e.version ^= 1 },
			func(e *netEvent0) { e.local[0]++ }, func(e *netEvent0) { e.remote[0]++ },
			func(e *netEvent0) { e.kind++ }, func(e *netEvent0) { e.drop = nil },
			func(e *netEvent0) { e.drop = &classifyDrop0{filterID: 182} },
		} {
			bad := ev
			change(&bad)
			if key.matches(&bad) {
				t.Fatalf("unrelated event %s #%d", addr, i)
			}
		}
	}
}
