//go:build wfp_lab

package wfp

import (
	"errors"
	"strings"
	"testing"
	"unsafe"
)

func TestOfflineAdmission(t *testing.T) {
	const consent = "VELUM_WFP_TEST_VM=offline-console-snapshot"
	if offlineEnvironment([]string{consent}) != nil || offlineEnvironment(nil) == nil {
		t.Fatal("expected a distinct offline opt-in")
	}
	for _, varName := range []string{"GITHUB_ACTIONS=true", "github_run_id=21", "CI=", "RUNNER_ENVIRONMENT=github-hosted",
		"RUNNER_OS=Windows", "VELUM_WFP_CHILD=owner", "VELUM_WFP_TEST_VM=isolated", "VELUM_WFP_TEST_VM=disposable-hosted"} {
		if offlineEnvironment([]string{consent, varName}) == nil || offlineEnvironment([]string{varName}) == nil {
			t.Errorf("accepted hosted or ambiguous environment %q", varName)
		}
	}
}

func TestOfflineRestartEvidence(t *testing.T) {
	before := restartEpoch{[16]byte{1}, 100}
	reboot := restartEpoch{[16]byte{2}, 200}
	service := restartEpoch{[16]byte{1}, 200}
	osTicket, err := offlineReceipt("before-windows", "", before)
	if err != nil {
		t.Fatal(err)
	}
	bfeTicket, err := offlineReceipt("before-bfe", "", before)
	if err != nil {
		t.Fatal(err)
	}
	for _, tc := range []struct {
		name, phase, receipt string
		now                  restartEpoch
		want                 bool
	}{
		{"new boot", "after-windows", osTicket, reboot, true},
		{"new BFE host", "after-bfe", bfeTicket, service, true},
		{"without reboot", "after-windows", osTicket, before, false},
		{"only BFE", "after-windows", osTicket, service, false},
		{"same BFE host", "after-bfe", bfeTicket, before, false},
		{"older BFE host", "after-bfe", bfeTicket, restartEpoch{before.boot, 99}, false},
		{"BFE after reboot", "after-bfe", bfeTicket, reboot, false},
		{"mixed experiments", "after-windows", bfeTicket, reboot, false},
		{"no boot evidence", "after-windows", osTicket, restartEpoch{}, false},
		{"reused input", "before-windows", osTicket, before, false},
		{"emergency without restart", "cleanup", osTicket, restartEpoch{}, true},
		{"incomplete", "cleanup", osTicket[:len(osTicket)-1], before, false},
		{"empty", "cleanup", "", before, false},
		{"unsupported version", "cleanup", "v2" + osTicket[2:], before, false},
		{"zero fields", "cleanup", "v1-bfe-" + strings.Repeat("A", 64), service, false},
		{"noncanonical", "cleanup", osTicket + "\n", service, false},
		{"unknown phase", "delete", osTicket, before, false},
	} {
		t.Run(tc.name, func(t *testing.T) {
			got, err := offlineReceipt(tc.phase, tc.receipt, tc.now)
			if (err == nil) != tc.want || tc.want && got != tc.receipt {
				t.Fatalf("unexpected receipt decision: %v", err)
			}
		})
	}
}

func offlineFixture(t *testing.T, receipt string, image [32]byte, luid uint64) loopbackPolicy {
	t.Helper()
	p, err := newPolicy(&fixture, "x", "S-1-5-21-1", offlineGeneration(receipt, image, luid))
	if err != nil {
		t.Fatal(err)
	}
	return loopbackPolicy{p, luid}
}

func TestOfflineLoopbackOnly(t *testing.T) {
	p := offlineFixture(t, "ticket", [32]byte{1}, testLUID)
	for _, slot := range []int{block4, block6} {
		f := p.filter(slot)
		if f.count != 2 || p.checkFilter(slot, f) != nil || p.policy.checkFilter(slot, f) == nil ||
			p.checkFilter(slot, p.policy.filter(slot)) == nil {
			t.Fatal("hosted and offline policy scopes were interchangeable")
		}
		conditions := unsafe.Slice(f.conditions, f.count)
		link := conditions[1]
		if link.field != localInterface || link.match != matchEqual || link.value.kind != fwpUint64 ||
			*(*uint64)(link.value.data) != testLUID {
			t.Fatal("missing exact loopback LUID")
		}
		conditions[0], conditions[1] = conditions[1], conditions[0]
		if p.checkFilter(slot, f) != nil {
			t.Fatal("refused identical conditions returned in another order")
		}
		other := testLUID + 1
		for _, invalid := range []condition0{
			conditions[1], {localInterface, 1, link.value}, {localInterface, matchEqual, value0{fwpUint64, nil}},
			{localInterface, matchEqual, value0{fwpUint64, unsafe.Pointer(&other)}},
		} {
			conditions[0] = invalid
			if p.checkFilter(slot, f) == nil {
				t.Fatal("accepted a missing, repeated or altered interface condition")
			}
		}
	}
}

func TestOfflineRemovalRequiresExactGeneration(t *testing.T) {
	epoch := restartEpoch{[16]byte{1}, 100}
	first, err := offlineReceipt("before-bfe", "", epoch)
	if err != nil {
		t.Fatal(err)
	}
	second, err := offlineReceipt("before-bfe", "", epoch)
	if err != nil || first == second {
		t.Fatal("expected independent generations")
	}
	current := offlineFixture(t, second, [32]byte{1}, testLUID)
	for _, stale := range []loopbackPolicy{
		offlineFixture(t, first, [32]byte{1}, testLUID),
		offlineFixture(t, second, [32]byte{2}, testLUID),
		offlineFixture(t, second, [32]byte{1}, testLUID+1),
	} {
		for _, op := range []operation{verify, removePublished, recoverPolicy} {
			s := &journalStore{simulatedStore{mask: 7}, current, stale}
			if err := transact(t.Context(), s, op); err == nil || s.mask != 7 ||
				strings.Contains(strings.Join(s.calls, ","), "remove") {
				t.Fatal("a stale receipt, different image or LUID authorized a mutation")
			}
		}
	}
	s := &journalStore{simulatedStore{mask: 7}, current, current}
	if transact(t.Context(), s, removePublished) != nil || transact(t.Context(), s, requireClean) != nil ||
		transact(t.Context(), s, removePublished) == nil {
		t.Fatal("expected one verified cleanup with no replay")
	}
}

// The server committed, but the client never received the reply. Aborting
// that session cannot undo an already durable transaction.
type offlineLostReply struct{ *journalStore }

func (s offlineLostReply) commit() error {
	if err := s.journalStore.commit(); err != nil {
		return err
	}
	return errors.New("lost BFE commit reply")
}

func TestOfflineRecoveryAfterLostCommitReply(t *testing.T) {
	for _, tc := range []struct {
		name          string
		op            operation
		before, after int
	}{
		{"publish", publish, 0, 7},
		{"remove", removePublished, 7, 0},
		{"fallback", recoverPolicy, 7, 0},
	} {
		t.Run(tc.name, func(t *testing.T) {
			plan := func() loopbackPolicy { return offlineFixture(t, "ticket", [32]byte{1}, testLUID) }
			s := offlineLostReply{&journalStore{simulatedStore{mask: tc.before}, plan(), plan()}}
			if err := transact(t.Context(), s, tc.op); err == nil || s.mask != tc.after {
				t.Fatalf("commit outcome: mask=%d err=%v", s.mask, err)
			}
			// A new controller only knows the receipt and durable objects.
			mask := s.mask
			for _, op := range []operation{recoverPolicy, recoverPolicy, requireClean} {
				fresh := &journalStore{simulatedStore{mask: mask}, s.installed, plan()}
				if err := transact(t.Context(), fresh, op); err != nil || fresh.mask != 0 {
					t.Fatalf("recovery operation %d: mask=%d err=%v", op, fresh.mask, err)
				}
				if mask == 0 && strings.Contains(strings.Join(fresh.calls, ","), "remove") {
					t.Fatalf("repeated removal on empty store: %v", fresh.calls)
				}
				mask = fresh.mask
			}
		})
	}
}

type offlineMixedJournal struct {
	loopbackPolicy
	ipv6 *filter0
}

func (p offlineMixedJournal) filter(slot int) *filter0 {
	if slot == block6 {
		return p.ipv6
	}
	return p.loopbackPolicy.filter(slot)
}

func TestOfflineRemovalRechecksLastFilter(t *testing.T) {
	plan := offlineFixture(t, "ticket", [32]byte{1}, testLUID)
	foreign := offlineFixture(t, "other", [32]byte{1}, testLUID)
	for _, tc := range []struct {
		name string
		ipv6 *filter0
	}{
		{"different receipt", foreign.filter(block6)},
		{"missing loopback condition", plan.policy.filter(block6)},
		{"different interface with original stamp", (loopbackPolicy{plan.policy, testLUID + 1}).filter(block6)},
	} {
		t.Run(tc.name, func(t *testing.T) {
			s := &journalStore{simulatedStore{mask: 7}, plan, plan}
			if err := transact(t.Context(), s, verify); err != nil {
				t.Fatal(err)
			}
			// Change only the last object between verification and cleanup.
			s.installed = offlineMixedJournal{plan, tc.ipv6}
			for _, op := range []operation{removePublished, recoverPolicy} {
				s.calls = nil
				if err := transact(t.Context(), s, op); err == nil || s.mask != 7 ||
					strings.Contains(strings.Join(s.calls, ","), "remove") {
					t.Fatalf("operation %d touched a mixed journal: %v (%v)", op, s.calls, err)
				}
			}
		})
	}
}

func TestOfflineRecoveryRechecksNamesAfterRollback(t *testing.T) {
	plan := func() loopbackPolicy { return offlineFixture(t, "ticket", [32]byte{1}, testLUID) }
	installed := plan()
	// Both filter deletions were staged when sublayer removal failed.
	first := &journalStore{simulatedStore{mask: 7, fail: "remove0"}, installed, plan()}
	if err := transact(t.Context(), first, removePublished); err == nil || first.mask != 7 ||
		!strings.HasSuffix(strings.Join(first.calls, ","), "remove2,remove1,remove0,abort") {
		t.Fatalf("expected full rollback: %v (%v)", first.calls, err)
	}
	for _, tc := range []struct {
		name  string
		label []uint16
	}{
		{"missing", nil},
		{"empty", []uint16{0}},
		{"renamed", []uint16{'y', 0}},
		{"suffix", []uint16{'x', 'y', 0}},
	} {
		t.Run(tc.name, func(t *testing.T) {
			// A replacement carries the same journal and conditions.
			f := installed.filter(block6)
			f.display.name = unsafe.SliceData(tc.label)
			fresh := &journalStore{simulatedStore{mask: first.mask}, offlineMixedJournal{installed, f}, plan()}
			if err := transact(t.Context(), fresh, recoverPolicy); err == nil || fresh.mask != 7 ||
				strings.Join(fresh.calls, ",") != "begin,read0,read1,read2,abort" {
				t.Fatalf("recovery touched a replacement: %v (%v)", fresh.calls, err)
			}
		})
	}
	fresh := &journalStore{simulatedStore{mask: first.mask}, installed, plan()}
	if err := transact(t.Context(), fresh, recoverPolicy); err != nil || fresh.mask != 0 {
		t.Fatalf("failed to recover unchanged objects: %v (%v)", fresh.calls, err)
	}
}
