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
	p, err := newPolicy(&fixture, &label, "S-1-5-21-1", offlineGeneration(receipt, image, luid))
	if err != nil {
		t.Fatal(err)
	}
	return loopbackPolicy{p, luid}
}

func TestOfflineLoopbackOnly(t *testing.T) {
	p := offlineFixture(t, "ticket", [32]byte{1}, testLUID)
	for _, slot := range []int{block4, block6} {
		f := p.filter(slot)
		if f.count != 2 || !p.matchesFilter(slot, f) || p.policy.matchesFilter(slot, f) ||
			p.matchesFilter(slot, p.policy.filter(slot)) {
			t.Fatal("hosted and offline policy scopes were interchangeable")
		}
		conditions := unsafe.Slice(f.conditions, f.count)
		link := conditions[1]
		if link.field != localInterface || link.match != matchEqual || link.value.kind != fwpUint64 ||
			*(*uint64)(link.value.data) != testLUID {
			t.Fatal("missing exact loopback LUID")
		}
		conditions[0], conditions[1] = conditions[1], conditions[0]
		if !p.matchesFilter(slot, f) {
			t.Fatal("refused identical conditions returned in another order")
		}
		other := testLUID + 1
		for _, invalid := range []condition0{
			conditions[1], {localInterface, 1, link.value}, {localInterface, matchEqual, value0{fwpUint64, nil}},
			{localInterface, matchEqual, value0{fwpUint64, unsafe.Pointer(&other)}},
		} {
			conditions[0] = invalid
			if p.matchesFilter(slot, f) {
				t.Fatal("accepted a missing, repeated or altered interface condition")
			}
		}
	}
}

type offlineStore struct {
	simulatedStore
	installed, expected loopbackPolicy
}

func (s *offlineStore) lookup(slot int) (bool, error) {
	ok, err := s.simulatedStore.lookup(slot)
	if err != nil || !ok {
		return ok, err
	}
	if slot == subLayer && !s.expected.matchesLayer(s.installed.layer()) ||
		slot != subLayer && !s.expected.matchesFilter(slot, s.installed.filter(slot)) {
		return false, errors.New("generation mismatch")
	}
	return true, nil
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
			s := &offlineStore{simulatedStore{mask: 7}, current, stale}
			if err := transact(t.Context(), s, op); err == nil || s.mask != 7 ||
				strings.Contains(strings.Join(s.calls, ","), "remove") {
				t.Fatal("a stale receipt, different image or LUID authorized a mutation")
			}
		}
	}
	s := &offlineStore{simulatedStore{mask: 7}, current, current}
	if transact(t.Context(), s, removePublished) != nil || transact(t.Context(), s, requireClean) != nil ||
		transact(t.Context(), s, removePublished) == nil {
		t.Fatal("expected one verified cleanup with no replay")
	}
}
