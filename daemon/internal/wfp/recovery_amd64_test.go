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
