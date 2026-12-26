//go:build wfp_lab && wfp_virtual_lab

package wfp

import (
	"errors"
	"fmt"
	"io"
	"net"
	"net/netip"
	"os"
	"path/filepath"
	"strconv"
	"syscall"
	"testing"
	"time"

	"golang.org/x/sys/windows"
)

type virtualAdapter struct {
	index uint32
	luid  uint64
	guid  windows.GUID
}

func currentVirtualAdapter(t *testing.T) virtualAdapter {
	t.Helper()
	iface, err := net.InterfaceByName("Velum")
	if err != nil || iface.Index <= 0 || strconv.Itoa(iface.Index) != os.Getenv("VELUM_WFP_VIRTUAL_INDEX") {
		t.Fatal("missing or replaced virtual adapter")
	}
	row := windows.MibIfRow2{InterfaceIndex: uint32(iface.Index)}
	if err := windows.GetIfEntry2Ex(windows.MibIfEntryNormal, &row); err != nil {
		t.Fatal(err)
	}
	id, err := tunnelID(row.InterfaceLuid)
	if err != nil || id != row.InterfaceGuid {
		t.Fatal("unexpected virtual adapter identity")
	}
	addrs, err := iface.Addrs()
	if err != nil {
		t.Fatal(err)
	}
	var raw []string
	for _, a := range addrs {
		raw = append(raw, a.String())
	}
	if err := checkVirtualAddresses(raw); err != nil {
		t.Fatal(err)
	}
	return virtualAdapter{row.InterfaceIndex, row.InterfaceLuid, id}
}

func (a virtualAdapter) exchange(t *testing.T, phase, network, nonce string) {
	t.Helper()
	if currentVirtualAdapter(t) != a {
		t.Fatal("virtual adapter changed before dial")
	}
	local, level := netip.MustParsePrefix(virtual4).Addr(), windows.IPPROTO_IP
	if network[3] == '6' {
		local, level = netip.MustParsePrefix(virtual6).Addr(), windows.IPPROTO_IPV6
	}
	target := netip.AddrPortFrom(local.Next(), 18080)
	deadline := time.Now().Add(6 * time.Second)
	d := net.Dialer{Deadline: deadline, Control: func(_, _ string, raw syscall.RawConn) error {
		var sockErr error
		err := raw.Control(func(fd uintptr) {
			const unicastIF = 31
			sockErr = windows.SetsockoptInt(windows.Handle(fd), level, unicastIF, virtualIndex(a.index, local.Is4()))
		})
		return errors.Join(err, sockErr)
	}}
	if network[:3] == "tcp" {
		d.LocalAddr = &net.TCPAddr{IP: local.AsSlice()}
	} else {
		d.LocalAddr = &net.UDPAddr{IP: local.AsSlice()}
	}
	c, err := d.DialContext(t.Context(), network, target.String())
	if err != nil {
		t.Fatal(err)
	}
	defer c.Close()
	if netip.MustParseAddrPort(c.LocalAddr().String()).Addr() != local || c.RemoteAddr().String() != target.String() {
		t.Fatal("virtual socket tuple changed")
	}
	if err := c.SetDeadline(deadline); err != nil {
		t.Fatal(err)
	}
	msg := nonce + ":" + phase + ":" + network + "\n"
	if n, err := io.WriteString(c, msg); err != nil || n != len(msg) {
		t.Fatalf("%s %s send: %d bytes, %v", phase, network, n, err)
	}
	want := "ack:" + msg
	buf := make([]byte, len(want)+1)
	var n int
	if network[:3] == "udp" {
		n, err = c.Read(buf)
	} else {
		n, err = io.ReadFull(c, buf[:len(want)])
	}
	if err != nil || string(buf[:n]) != want || currentVirtualAdapter(t) != a {
		t.Fatalf("%s %s missing virtual peer acknowledgement: %v", phase, network, err)
	}
	fmt.Println("WFP_VIRTUAL_ACK", phase, network)
}

func (a virtualAdapter) stage(t *testing.T, phase, nonce string, filters *nativePolicy) {
	t.Helper()
	for _, network := range []string{"tcp4", "udp4", "tcp6", "udp6"} {
		a.exchange(t, phase, network, nonce)
	}
	if (phase == "guard") != (filters != nil) {
		t.Fatal("wrong WFP observation phase")
	}
	fmt.Println("WFP_VIRTUAL_LOOPBACK", phase, checkLoopback(t, filters))
	control(t)
}

// Only scripts/tests/windows_wfp_virtual.py provides the on-link peers.
// No persistent filters or changes to BFE settings are needed.
func TestHostedVirtualProbe(t *testing.T) {
	path, err := hostedExecutable(probeName)
	if err != nil {
		t.Fatal(err)
	}
	nonce := os.Getenv("VELUM_WFP_VIRTUAL_NONCE")
	if os.Getenv("VELUM_WFP_VIRTUAL") != "on-link" || len(nonce) != 32 {
		t.Fatal("requires explicit hosted virtual fixture")
	}
	if lockedImage(t, path) != lockedImage(t, filepath.Join(filepath.Dir(path), controlName)) {
		t.Fatal("control differs from probe")
	}
	if err := runPersistent(t.Context(), requireClean); err != nil {
		t.Fatal(err)
	}
	a := currentVirtualAdapter(t)
	a.stage(t, "before", nonce, nil)
	g, err := openDynamicProbe(t.Context(), a.luid)
	if g != nil {
		t.Cleanup(func() {
			if err := g.Close(); err != nil {
				t.Errorf("close dynamic probe: %v", err)
			}
		})
	}
	if err != nil {
		t.Fatal(err)
	}
	// The test is the sole owner until Close. Borrow the event reader only,
	// without creating any persistent objects or altering BFE logging.
	e, ok := g.engine.(*nativeEngine)
	if !ok || e.freeEvents == nil || checkDropIDs(e.blockIDs) != nil {
		t.Fatal("missing dynamic filter IDs")
	}
	a.stage(t, "guard", nonce, &nativePolicy{nativeEngine: e, ids: e.blockIDs, free: e.freeEvents})
	if err := g.Close(); err != nil {
		t.Fatal(err)
	}
	a.stage(t, "after", nonce, nil)
	fmt.Println("WFP_VIRTUAL_RESTORED")
}
