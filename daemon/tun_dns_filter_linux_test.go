//go:build linux

package main

import (
	"context"
	"encoding/binary"
	"net"
	"net/netip"
	"os"
	"os/exec"
	"strings"
	"testing"

	"github.com/sagernet/netlink/nl"
	"golang.org/x/sys/unix"
)

func TestDNSFilterTableReceipt(t *testing.T) {
	f := &dnsFilter{table: "velum_dns_example", port: 1871}
	first := []byte{unix.NFPROTO_INET, unix.NFNETLINK_V0, 0, 0}
	body := func(name string, flags, port uint32) []byte {
		b := append([]byte(nil), first...)
		b = append(b, dnsName(unix.NFTA_TABLE_NAME, name)...)
		b = append(b, dnsNumber(unix.NFTA_TABLE_FLAGS, flags)...)
		return append(b, dnsNumber(dnsTableOwnerAttr, port)...)
	}
	ok := body(f.table, 2, f.port)
	if !f.owns(ok) {
		t.Fatal("owner receipt was rejected")
	}
	for _, bad := range [][]byte{
		body(f.table+"_", 2, f.port), body(f.table, 6, f.port), body(f.table, 0, f.port), body(f.table, 2, f.port+1),
		ok[:len(ok)-8], ok[:len(ok)-1], append(append([]byte{}, ok...), 0),
		append(append([]byte{}, ok...), dnsNumber(dnsTableOwnerAttr, f.port)...),
		append([]byte{unix.NFPROTO_IPV4}, ok[1:]...),
	} {
		if f.owns(bad) {
			t.Fatal("unsafe table accepted")
		}
	}
}

func TestDNSFilterChecksAllAcknowledgements(t *testing.T) {
	f := &dnsFilter{port: 125, table: "velum_dns_example"}
	plan := f.policy(991)
	if len(plan) != 6 || plan[0].Flags&unix.NLM_F_EXCL == 0 {
		t.Fatal("non-exclusive create or incomplete DNS policy")
	}
	ack := func(r *nl.NetlinkRequest) []byte {
		a := nl.NewNetlinkRequest(unix.NLMSG_ERROR, 0)
		a.Seq = r.Seq
		a.Pid = f.port
		a.AddRawData(tunU32(0))
		a.AddRawData(r.Serialize()[:unix.NLMSG_HDRLEN])
		return a.Serialize()
	}
	pending := make(dnsPending)
	var all []byte
	for _, r := range plan {
		pending.encode(r)
		all = append(all, ack(r)...)
	}
	if err := f.receipt(all, pending); err != nil || len(pending) != 0 {
		t.Fatal("batch not confirmed", err)
	}
	if f.receipt(all, pending) == nil {
		t.Fatal("replayed batch accepted")
	}
	r := plan[0]
	pending.encode(r)
	for _, offset := range []int{8, 12, 16, 20, 24, 26, 28, 32} {
		b := ack(r)
		b[offset] ^= 1
		if f.receipt(b, pending) == nil || len(pending) != 1 {
			t.Error("damaged receipt accepted", offset)
		}
	}
	q := dnsNftMessage(unix.NFT_MSG_GETTABLE, 0, dnsName(unix.NFTA_TABLE_NAME, f.table))
	pending.encode(q)
	if f.receipt(ack(q), pending) == nil {
		t.Fatal("ACK treated as proof of ownership")
	}
	for _, failed := range []*nl.NetlinkRequest{r, nl.NewNetlinkRequest(unix.NFNL_MSG_BATCH_END, 0)} {
		b := ack(failed)
		binary.NativeEndian.PutUint32(b[unix.NLMSG_HDRLEN:], ^uint32(unix.EPERM-1))
		if f.receipt(b, pending) != unix.EPERM || len(pending) != 2 {
			t.Fatal("failure lost")
		}
	}
}

// Only reachable through TestF2NetworkNamespace after its isolation checks.
// No rule is ever created by the ordinary Go unit test suite.
func testDNSFilterOwnership(t *testing.T) {
	ctx := context.Background()
	nft := func(args ...string) string {
		b, err := exec.Command("nft", append([]string{"-n"}, args...)...).CombinedOutput()
		if err != nil {
			t.Fatalf("nft: %s: %v", b, err)
		}
		return string(b)
	}
	const uid = 998
	const id = "a1234567890123456789012345678901"
	const other = "b1234567890123456789012345678901"
	foreign := "velum_dns_" + other
	nft("add", "table", "inet", foreign)
	nft("add", "chain", "inet", foreign, "foreign_chain")
	baseline := nft("list", "table", "inet", foreign)
	if collision, err := newDNSFilter(ctx, uid, other); err == nil {
		collision.file.Close()
		t.Fatal("adopted existing table")
	}
	f, err := newDNSFilter(ctx, uid, id)
	mustF2(t, err)
	defer f.file.Close()
	// Use the fixture's interface index, never a link from the host.
	link, err := net.InterfaceByName("f2uplink")
	mustF2(t, err)
	mustF2(t, f.permit(ctx, uid, link.Index, []netip.Addr{netip.MustParseAddr("172.28.0.2"), netip.MustParseAddr("fdfe:7665:6c75::2")}))
	// nft may annotate the first line with the current holder's process
	// name. It changes from this test to cat when the parent closes its FD.
	// Keep the kernel table name, flags and every rule in the comparison.
	policy := func() string {
		first, rest, ok := strings.Cut(nft("list", "table", "inet", f.table), "\n")
		header, _, _ := strings.Cut(first, " # progname ")
		if !ok || header != "table inet "+f.table+" {" {
			t.Fatal("wrong owner table", header)
		}
		return rest
	}
	readback := policy()
	if strings.Count(readback, " drop") != 4 || !strings.Contains(readback, "172.28.0.2") || !strings.Contains(readback, "fdfe:7665:6c75::2") {
		t.Fatalf("unconfirmed filter: %s", readback)
	}
	// Model a supervisor dying before its child. Losing the final descriptor
	// by SIGKILL must remove only this session's table, without a defer.
	child := exec.Command("cat")
	child.ExtraFiles = []*os.File{f.file}
	input, err := child.StdinPipe()
	mustF2(t, err)
	defer input.Close()
	mustF2(t, child.Start())
	defer func() {
		if child.ProcessState == nil {
			_ = child.Process.Kill()
			_ = child.Wait()
		}
	}()
	mustF2(t, f.file.Close())
	if held := policy(); held != readback {
		t.Fatalf("filter changed: %q => %q", readback, held)
	}
	mustF2(t, child.Process.Kill())
	if child.Wait() == nil {
		t.Fatal("expected SIGKILL")
	}
	waitF2(t, func() bool { return !strings.Contains(nft("list", "tables"), f.table) })
	if nft("list", "table", "inet", foreign) != baseline {
		t.Fatal("foreign table changed")
	}
}
