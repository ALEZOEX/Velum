//go:build linux

package main

import (
	"bytes"
	"testing"

	"golang.org/x/sys/unix"
)

func TestTUNResolverIdentity(t *testing.T) {
	for _, c := range []struct {
		kind, uid    uint32
		resolver, ok bool
	}{
		{unix.S_IFDIR | 0755, 0, false, true},
		{unix.S_IFDIR | 0755, 0, true, false},
		{unix.S_IFDIR | 0755, 989, true, true},
		{unix.S_IFDIR | 0755, 989, false, false},
		{unix.S_IFDIR | 0775, 989, true, false},
		{unix.S_IFDIR | 0777, 0, false, false},
		{unix.S_IFDIR | 0755, 65534, true, false},
		{unix.S_IFLNK | 0700, 989, true, false},
		{unix.S_IFREG | 0700, 0, false, false},
	} {
		if validResolverDir(c.kind, c.uid, c.resolver) != c.ok {
			t.Errorf("wrong runtime directory decision for %+v", c)
		}
	}
}

func TestTUNResolverPolicy(t *testing.T) {
	const uid, mark = 989, 1234567
	if len(tunResolverRules(0, mark)) != 0 {
		t.Fatal("no resolved must not capture daemon traffic")
	}
	rules := tunResolverRules(uid, mark)
	if len(rules) != 8 {
		t.Fatalf("got %d rules", len(rules))
	}
	for i, o := range rules {
		family := []byte{unix.AF_INET, unix.AF_INET6}[i/4]
		port := []uint16{53, 853}[i/2%2]
		action := []byte{unix.FR_ACT_TO_TBL, unix.FR_ACT_UNREACHABLE}[i%2]
		table := []uint32{linuxTUNTable, 0}[i%2]
		a, err := tunAttrs(o.Wire)
		mustF2(t, err)
		ports := a[unix.FRA_DPORT_RANGE]
		if o.Kind != "rule" || !o.marked(mark) || o.Wire[0] != family || o.Wire[7] != action ||
			tunValue(a, unix.FRA_PRIORITY) != linuxTUNRuleStart || tunValue(a, unix.FRA_TABLE) != table ||
			!bytes.Equal(a[unix.FRA_UID_RANGE], append(tunU32(uid), tunU32(uid)...)) ||
			len(ports) != 4 || tunEndian.Uint16(ports[:2]) != port || tunEndian.Uint16(ports[2:]) != port {
			t.Fatalf("invalid resolver policy at %d: %x", i, o.Wire)
		}
	}
}

func TestTUNResolverCannotExtendUnconfirmedPrefix(t *testing.T) {
	j := tunJournal{Objects: tunResolverRules(989, 1234567)}
	j.Hash = tunPlanHash(j.Objects)
	j.Attempt = len(j.Objects) - 1
	lease := &tunLease{}
	if err := lease.extend(&j, nil, nil); err == nil {
		t.Fatal("accepted partial prefix")
	}
	j.Attempt++
	j.Objects[0] = j.Objects[1]
	if err := lease.extend(&j, nil, nil); err == nil {
		t.Fatal("accepted modified prefix")
	}
}
