//go:build wfp_lab

package wfp

import (
	"context"
	"errors"
	"reflect"
	"testing"
)

// Interrupt only after BFE has staged the first deletion. Exercise the
// normal ownership checks and abort path, never commit this transaction.
type interruptedRemoval struct {
	policyStore
	interruption error
	rolledBack   bool
}

func (s *interruptedRemoval) remove(slot int) error {
	if err := s.policyStore.remove(slot); err != nil {
		return err
	}
	return s.interruption
}

func (s *interruptedRemoval) commit() error {
	return errors.New("unexpected commit during interrupted WFP removal")
}

func (s *interruptedRemoval) abort() error {
	err := s.policyStore.abort()
	s.rolledBack = err == nil
	return err
}

func exerciseRemovalRollback(ctx context.Context, store policyStore) error {
	s := &interruptedRemoval{policyStore: store, interruption: errors.New("injected interruption after first WFP deletion")}
	err := transact(ctx, s, removePublished)
	// transact joins the deletion error and any abort error. Seeing just
	// the injected error in the chain cannot establish a successful abort.
	if !errors.Is(err, s.interruption) || !s.rolledBack {
		return errors.Join(errors.New("WFP removal rollback unconfirmed"), err)
	}
	return ctx.Err()
}

func TestRemovalRollbackEvidence(t *testing.T) {
	for _, tc := range []struct {
		name   string
		mask   int
		fail   string
		wantOK bool
	}{
		{"complete", 7, "", true},
		{"missing", 0, "", false},
		{"partial", 3, "", false},
		{"read failure", 7, "read2", false},
		{"deletion failure", 7, "remove2", false},
		{"abort failure", 7, "abort", false},
	} {
		t.Run(tc.name, func(t *testing.T) {
			s := &simulatedStore{mask: tc.mask, fail: tc.fail}
			err := exerciseRemovalRollback(t.Context(), s)
			want := []string{"begin", "read0", "read1", "read2"}
			if tc.mask == 7 && tc.fail != "read2" {
				want = append(want, "remove2")
			}
			if (err == nil) != tc.wantOK || s.mask != tc.mask || !reflect.DeepEqual(s.calls, append(want, "abort")) {
				t.Fatalf("remaining=%d calls=%v err=%v", s.mask, s.calls, err)
			}
			if tc.wantOK {
				retry := &simulatedStore{mask: s.mask}
				if err := transact(t.Context(), retry, removePublished); err != nil || retry.mask != 0 {
					t.Fatalf("retry remaining=%d err=%v", retry.mask, err)
				}
			}
		})
	}
}

// The supervised child must never commit, even if its parent disappears.
// Publication already reads back every staged object in transact. For removal
// also verify that all three keys are absent inside this transaction.
type beforeCommit struct {
	policyStore
	op    operation
	ready func()
}

func (s beforeCommit) commit() error {
	switch s.op {
	case publish:
	case removePublished:
		for i := range objectCount {
			found, err := s.lookup(i)
			if err != nil {
				return err
			}
			if found {
				return errors.New("staged WFP deletion incomplete")
			}
		}
	default:
		return errors.New("unexpected WFP interruption phase")
	}
	s.ready()
	return errors.New("WFP process survived until after the commit barrier")
}

func TestInterruptedCommitBarrier(t *testing.T) {
	for _, tc := range []struct {
		name      string
		op        operation
		mask      int
		fail      string
		wantReady bool
	}{
		{"publish", publish, 0, "", true},
		{"remove", removePublished, 7, "", true},
		{"occupied", publish, 7, "", false},
		{"partial", removePublished, 3, "", false},
		{"missing", removePublished, 0, "", false},
		{"last add failed", publish, 0, "add2", false},
		{"last removal failed", removePublished, 7, "remove0", false},
		{"verification only", verify, 7, "", false},
	} {
		t.Run(tc.name, func(t *testing.T) {
			store := &simulatedStore{mask: tc.mask, fail: tc.fail}
			ready := false
			guard := beforeCommit{store, tc.op, func() {
				if ready || store.mask != tc.mask || store.pending != (7^tc.mask) {
					t.Fatalf("unexpected transaction at commit barrier: %+v", store)
				}
				ready = true
			}}
			if err := transact(t.Context(), guard, tc.op); err == nil || ready != tc.wantReady ||
				store.mask != tc.mask || store.calls[len(store.calls)-1] != "abort" {
				t.Fatalf("ready=%t store=%+v err=%v", ready, store, err)
			}
		})
	}
}

func TestRemovalBarrierRequiresVerifiedAbsence(t *testing.T) {
	for _, fault := range []string{"still present", "lookup error"} {
		t.Run(fault, func(t *testing.T) {
			store := &simulatedStore{mask: 7}
			store.after = func(call string) {
				if call == "remove0" {
					if fault == "still present" {
						store.pending |= 1 << block6
					} else {
						store.fail = "read2"
					}
				}
			}
			writer := beforeCommit{store, removePublished, func() {
				t.Fatal("announced removal without verifying absence")
			}}
			if err := transact(t.Context(), writer, removePublished); err == nil || store.mask != 7 ||
				store.calls[len(store.calls)-1] != "abort" {
				t.Fatalf("store=%+v err=%v", store, err)
			}
		})
	}
}
