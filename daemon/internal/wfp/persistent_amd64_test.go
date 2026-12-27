package wfp

import (
	"context"
	"crypto/sha256"
	"errors"
	"fmt"
	"reflect"
	"strings"
	"testing"
	"unsafe"
)

func TestHostedRunRefusesMissingOrAlteredContext(t *testing.T) {
	env := map[string]string{
		"GITHUB_ACTIONS": "true", "GITHUB_WORKFLOW": "Windows runtime", "GITHUB_JOB": "wfp",
		"GITHUB_EVENT_NAME": "push", "GITHUB_REF": "refs/heads/main",
		"RUNNER_ENVIRONMENT": "github-hosted", "RUNNER_OS": "Windows", "RUNNER_ARCH": "X64",
		"VELUM_WFP_TEST_VM": "disposable-hosted", "GITHUB_RUN_ID": "321", "GITHUB_RUN_ATTEMPT": "2",
	}
	get := func(s string) string { return env[s] }
	if run, err := hostedRun(get); run != "321/2" || err != nil {
		t.Fatalf("hosted generation %q: %v", run, err)
	}
	for key := range env {
		t.Run(key, func(t *testing.T) {
			for _, value := range []string{"", "self-hosted", "refs/heads/feature", "pull_request"} {
				_, err := hostedRun(func(s string) string {
					if s == key {
						return value
					}
					return env[s]
				})
				if err == nil {
					t.Errorf("accepted %q for %s", value, key)
				}
			}
		})
	}
}

func TestPersistentApplicationJournal(t *testing.T) {
	const owner = "S-1-5-21-1"
	p, err := newPolicy(&fixture, "x", owner, "17/1")
	if err != nil {
		t.Fatal(err)
	}
	other := &byteBlob{size: 2, data: &[]byte{'y', 0}[0]}
	labels := map[guid]bool{}
	for _, k := range p.keys {
		if k == (guid{}) || labels[k] {
			t.Fatalf("invalid or duplicate key %v", k)
		}
		labels[k] = true
	}
	l := p.layer()
	if l.flags != 1 || l.provider != nil || !p.matchesLayer(l) {
		t.Fatal("unexpected persistent sublayer")
	}
	// The hosted BFE mapped 1 to 11. Never accept a newly assigned
	// weight just because the other fields match our journal.
	if l.weight < 0x4000 || l.weight >= 0x8000 {
		t.Fatalf("unexpected probe weight %d", l.weight)
	}
	for _, altered := range []uint16{1, 11, l.weight + 1} {
		changed := *l
		changed.weight = altered
		if p.matchesLayer(&changed) {
			t.Fatalf("accepted changed sublayer weight %d", altered)
		}
	}
	reopened, err := newPolicy(&fixture, "x", owner, "17/1")
	if err != nil || !reopened.matchesLayer(l) {
		t.Fatalf("could not reconstruct the probe sublayer: %v", err)
	}
	renamed := *l
	renamed.display.name = &[]uint16{'y', 0}[0]
	if reopened.matchesLayer(&renamed) {
		t.Fatal("renamed sublayer accepted")
	}
	described := *l
	described.display.description = &[]uint16{'y', 0}[0]
	if reopened.matchesLayer(&described) {
		t.Fatal("sublayer with an unexpected description accepted")
	}
	l.flags = 0
	if p.matchesLayer(l) {
		t.Fatal("non-persistent sublayer accepted")
	}
	for _, slot := range []int{block4, block6} {
		f := p.filter(slot)
		if f.layer != []guid{{}, connect4, connect6}[slot] || f.action.kind != actionBlock ||
			f.flags != 1 || f.count != 1 || f.conditions.field != appID || p.checkFilter(slot, f) != nil {
			t.Fatalf("unsafe persistent filter in slot %d", slot)
		}
		// Native BFE readback on the hosted Windows VM.
		f.flags = 0x41
		if p.checkFilter(slot, f) != nil {
			t.Fatal("indexed persistent filter rejected")
		}
		for _, flags := range []uint32{0x40, 0x61, 0x43, 0x45, 0x49, 0x80000041} {
			f.flags = flags
			if p.checkFilter(slot, f) == nil {
				t.Fatalf("accepted unsafe flags %#x", flags)
			}
		}
	}
	for _, tc := range []struct {
		name       string
		app        *byteBlob
		owner, run string
	}{
		{"other account", &fixture, "S-1-5-21-2", "17/1"},
		{"different attempt", &fixture, owner, "17/2"},
		{"other path", other, owner, "17/1"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			q, e := newPolicy(tc.app, "x", tc.owner, tc.run)
			if e != nil {
				t.Fatal(e)
			}
			if p.matchesLayer(q.layer()) || p.checkFilter(block4, q.filter(block4)) == nil || p.tag == q.tag {
				t.Fatal("foreign journal accepted")
			}
			if (p.keys == q.keys) != (tc.app == &fixture) {
				t.Fatal("key discovery must depend on app ID only")
			}
		})
	}
	for _, tc := range []struct {
		name   string
		change func(*filter0)
	}{
		{"permit", func(f *filter0) { f.action.kind = actionPermit }},
		{"missing condition", func(f *filter0) { f.count = 0 }},
		{"extra condition", func(f *filter0) { f.count = 2 }},
		{"foreign layer", func(f *filter0) { f.layer = connect6 }},
		{"foreign sublayer", func(f *filter0) { f.subLayer = testKey }},
		{"wrong key", func(f *filter0) { f.key = testKey }},
		{"provider", func(f *filter0) { f.provider = &testKey }},
		{"flags", func(f *filter0) { f.flags |= 4 }},
		{"unmarked", func(f *filter0) { f.providerData = byteBlob{} }},
		{"wrong application", func(f *filter0) { f.conditions.value.data = unsafe.Pointer(other) }},
		{"wildcard", func(f *filter0) { f.conditions.match = 1 }},
		{"invalid weight", func(f *filter0) { f.weight.data = nil }},
		{"incorrect type", func(f *filter0) { f.conditions.value.kind = fwpUint64 }},
	} {
		t.Run(tc.name, func(t *testing.T) {
			f := p.filter(block4)
			tc.change(f)
			if p.checkFilter(block4, f) == nil {
				t.Fatal("altered filter accepted")
			}
		})
	}
}

func TestFilterReadbackMetadata(t *testing.T) {
	p, err := newPolicy(&fixture, "x", "S-1-5-21-1", "17/1")
	if err != nil {
		t.Fatal(err)
	}
	for _, slot := range []int{block4, block6} {
		f := p.filter(slot)
		// Readback adds runtime metadata. Only the first half of the context
		// union is part of rawContext. Neither field identifies the owner.
		weight := uint64(1)
		f.flags |= filterIndexed
		f.display.description = new(uint16)
		f.id = 1<<32 + uint64(slot)
		f.effectiveWeight = value0{fwpUint64, unsafe.Pointer(&weight)}
		f.context[1] = ^uint64(0)
		if err := p.checkFilter(slot, f); err != nil {
			t.Fatalf("rejected readback in slot %d: %v", slot, err)
		}
	}
	for _, ids := range [][objectCount]uint64{{0, 0, 2}, {0, 1, 0}, {0, 1, 1}} {
		if checkDropIDs(ids) == nil {
			t.Fatalf("ambiguous drop attribution for %v", ids)
		}
	}
	if err := checkDropIDs([objectCount]uint64{0, 1, 1<<32 + 1}); err != nil {
		t.Fatal(err)
	}
}

type simulatedStore struct {
	mask, pending int
	calls         []string
	fail          string
	after         func(string)
}

func (s *simulatedStore) call(op string) error {
	s.calls = append(s.calls, op)
	if s.after != nil {
		s.after(op)
	}
	if op == s.fail {
		return errors.New("injected BFE failure")
	}
	return nil
}
func (s *simulatedStore) begin() error { s.pending = s.mask; return s.call("begin") }
func (s *simulatedStore) lookup(slot int) (bool, error) {
	return s.pending&(1<<slot) != 0, s.call(fmt.Sprintf("read%d", slot))
}
func (s *simulatedStore) add(slot int) error {
	s.pending |= 1 << slot
	return s.call(fmt.Sprintf("add%d", slot))
}
func (s *simulatedStore) remove(slot int) error {
	s.pending &^= 1 << slot
	return s.call(fmt.Sprintf("remove%d", slot))
}
func (s *simulatedStore) commit() error {
	if err := s.call("commit"); err != nil {
		return err
	}
	s.mask = s.pending
	return nil
}
func (s *simulatedStore) abort() error { return s.call("abort") }

// A fresh controller must reconstruct the journal from its own identity.
type journalPolicy interface {
	layer() *subLayer0
	filter(int) *filter0
	matchesLayer(*subLayer0) bool
	checkFilter(int, *filter0) error
}

type journalStore struct {
	simulatedStore
	installed, expected journalPolicy
}

func (s *journalStore) lookup(slot int) (bool, error) {
	ok, err := s.simulatedStore.lookup(slot)
	if err != nil || !ok {
		return ok, err
	}
	if slot != subLayer {
		if err := s.expected.checkFilter(slot, s.installed.filter(slot)); err != nil {
			return false, err
		}
	} else if !s.expected.matchesLayer(s.installed.layer()) {
		return false, errors.New("generation mismatch")
	}
	return true, nil
}

type alteredLastFilter struct {
	*policy
	alter func(*filter0)
}

func (p alteredLastFilter) filter(slot int) *filter0 {
	f := p.policy.filter(slot)
	if slot == block6 {
		p.alter(f)
	}
	return f
}

func TestPersistentRefusesAlteredLastFilter(t *testing.T) {
	p, err := newPolicy(&fixture, "x", "S-1-5-21-1", "17/1")
	if err != nil {
		t.Fatal(err)
	}
	for name, alter := range map[string]func(*filter0){
		"description":       func(f *filter0) { f.display.description = &[]uint16{'y', 0}[0] },
		"action.filterType": func(f *filter0) { f.action.filterType = testKey },
		"rawContext":        func(f *filter0) { f.context[0] = 1 },
		"providerData":      func(f *filter0) { f.providerData = byteBlob{} },
		"weight value":      func(f *filter0) { *(*uint64)(f.weight.data) = 2 },
		"App ID fieldKey":   func(f *filter0) { f.conditions.field = localInterface },
		"App ID value":      func(f *filter0) { f.conditions.value.data = nil },
	} {
		t.Run(name, func(t *testing.T) {
			for _, op := range []operation{verify, removePublished, recoverPolicy, publish} {
				mask := 7
				want := []string{"begin", "read0", "read1", "read2"}
				if op == publish {
					mask = 0
					want = append(want, "add0", "add1", "add2", "read0", "read1", "read2")
				}
				s := &journalStore{simulatedStore{mask: mask}, alteredLastFilter{p, alter}, p}
				if err := transact(t.Context(), s, op); err == nil || !strings.Contains(err.Error(), name) || s.mask != mask ||
					!reflect.DeepEqual(s.calls, append(want, "abort")) {
					t.Errorf("operation %d failed to reject altered IPv6 filter: %v (%v)", op, s.calls, err)
				}
			}
		})
	}
}

func TestHostedRecoveryRequiresPublishingImage(t *testing.T) {
	const run = "321/2"
	publishedImage := sha256.Sum256([]byte("original probe"))
	replacement := sha256.Sum256([]byte("replacement probe"))
	plan := func(generation string) *policy {
		t.Helper()
		p, err := newPolicy(&fixture, "x", "S-1-5-21-1", generation)
		if err != nil {
			t.Fatal(err)
		}
		return p
	}
	expected := plan(hostedGeneration(run, publishedImage))
	for name, generation := range map[string]string{
		"same path and attempt, different image": hostedGeneration(run, replacement),
		"same image, different attempt":          hostedGeneration("321/3", publishedImage),
		"legacy journal without image":           run,
	} {
		t.Run(name, func(t *testing.T) {
			installed := plan(generation)
			if expected.keys != installed.keys {
				t.Fatal("changing the image or attempt hid the old objects")
			}
			for _, slot := range []int{block4, block6} {
				if expected.checkFilter(slot, installed.filter(slot)) == nil {
					t.Fatalf("filter %d accepted a different generation", slot)
				}
			}
			for _, op := range []operation{verify, removePublished, recoverPolicy} {
				s := &journalStore{simulatedStore{mask: 7}, installed, expected}
				if err := transact(t.Context(), s, op); err == nil || s.mask != 7 ||
					!reflect.DeepEqual(s.calls, []string{"begin", "read0", "abort"}) {
					t.Fatalf("operation %d accepted another generation: %v", op, s.calls)
				}
			}
		})
	}
	installed := plan(hostedGeneration(run, publishedImage))
	s := &journalStore{simulatedStore{mask: 7}, installed, expected}
	for _, op := range []operation{verify, recoverPolicy, requireClean} {
		if err := transact(t.Context(), s, op); err != nil {
			t.Fatalf("same-image recovery failed during operation %d: %v", op, err)
		}
	}
}

func TestPersistentRecovery(t *testing.T) {
	s := &simulatedStore{}
	ctx := t.Context()
	for _, op := range []operation{
		requireClean, publish, verify, removePublished, recoverPolicy, requireClean,
		publish, verify, recoverPolicy, recoverPolicy, requireClean,
	} {
		s.calls = nil
		before := s.mask
		if err := transact(ctx, s, op); err != nil {
			t.Fatal(err)
		}
		want := []string{"begin", "read0", "read1", "read2"}
		if op == publish {
			want = append(want, "add0", "add1", "add2", "read0", "read1", "read2")
		}
		if (op == recoverPolicy || op == removePublished) && before != 0 {
			want = append(want, "remove2", "remove1", "remove0")
		}
		want = append(want, "commit")
		if !reflect.DeepEqual(s.calls, want) {
			t.Fatalf("calls=%v, want=%v", s.calls, want)
		}
	}
}

func TestPersistentRefusalBeforeMutation(t *testing.T) {
	for _, op := range []operation{publish, recoverPolicy, removePublished, verify, requireClean} {
		for mask := 0; mask <= 7; mask++ {
			if mask == 0 && (op == requireClean || op == publish || op == recoverPolicy) ||
				mask == 7 && (op == recoverPolicy || op == removePublished || op == verify) {
				continue
			}
			t.Run(fmt.Sprintf("op%d_mask%d", op, mask), func(t *testing.T) {
				s := &simulatedStore{mask: mask}
				if err := transact(t.Context(), s, op); err == nil || s.mask != mask ||
					!reflect.DeepEqual(s.calls, []string{"begin", "read0", "read1", "read2", "abort"}) {
					t.Fatalf("unexpected mutation: %v (%v)", s.calls, err)
				}
			})
		}
	}
}

func TestRejectUnverifiableStagedPolicy(t *testing.T) {
	for slot := range objectCount {
		for _, missing := range []bool{false, true} {
			s := new(simulatedStore)
			s.after = func(op string) {
				if op == "add2" {
					if missing {
						s.pending &^= 1 << slot
					} else {
						s.fail = fmt.Sprintf("read%d", slot)
					}
				}
			}
			if err := transact(t.Context(), s, publish); err == nil || s.mask != 0 || s.calls[len(s.calls)-1] != "abort" {
				t.Fatalf("unverifiable staged object %d was committed: %v", slot, s.calls)
			}
		}
	}
}

func TestPersistentAtomicFaults(t *testing.T) {
	for _, tc := range []struct {
		name   string
		op     operation
		mask   int
		writes []string
	}{
		{"publish", publish, 0, []string{"add0", "add1", "add2"}},
		{"remove published", removePublished, 7, []string{"remove2", "remove1", "remove0"}},
		{"recover", recoverPolicy, 7, []string{"remove2", "remove1", "remove0"}},
	} {
		stages := append([]string{"begin", "read0", "read1", "read2"}, tc.writes...)
		for _, stage := range append(stages, "commit") {
			t.Run(tc.name+"_"+stage, func(t *testing.T) {
				s := &simulatedStore{mask: tc.mask, fail: stage}
				if err := transact(t.Context(), s, tc.op); err == nil || s.mask != tc.mask {
					t.Fatal("failed transaction was published")
				}
				if stage != "begin" && s.calls[len(s.calls)-1] != "abort" {
					t.Fatal("missing abort")
				}
			})
		}
		t.Run(tc.name+"_cancel", func(t *testing.T) {
			ctx, cancel := context.WithCancel(t.Context())
			defer cancel()
			s := &simulatedStore{mask: tc.mask, after: func(op string) {
				if op == tc.writes[2] {
					cancel()
				}
			}}
			if err := transact(ctx, s, tc.op); !errors.Is(err, context.Canceled) || s.mask != tc.mask {
				t.Fatalf("unexpected cancellation: %v", err)
			}
		})
	}
}

// A successful fallback must never erase the evidence of a leaked policy.
// Always attempt recovery, even when the initial inspection failed.
func verifyHostedFallback(ctx context.Context, run func(context.Context, operation) error) error {
	before := run(ctx, requireClean)
	if before != nil {
		before = fmt.Errorf("expected no probe objects before fallback: %w", before)
	}
	return errors.Join(before, run(ctx, recoverPolicy), run(ctx, requireClean))
}

func TestHostedFallbackEvidence(t *testing.T) {
	for _, tc := range []struct {
		name       string
		mask, want int
		fail       int
	}{
		{"already clean", 0, 0, 0},
		{"owned leak still fails after recovery", 7, 0, 0},
		{"incomplete journal untouched", 3, 3, 0},
		{"inspection error does not skip recovery", 7, 0, 1},
		{"fallback error", 0, 0, 2},
		{"final inspection error", 0, 0, 3},
	} {
		t.Run(tc.name, func(t *testing.T) {
			s := &simulatedStore{mask: tc.mask}
			var ops []operation
			err := verifyHostedFallback(t.Context(), func(ctx context.Context, op operation) error {
				ops = append(ops, op)
				if len(ops) == tc.fail {
					return errors.New("injected session failure")
				}
				return transact(ctx, s, op)
			})
			if (err == nil) != (tc.mask == 0 && tc.fail == 0) || s.mask != tc.want ||
				!reflect.DeepEqual(ops, []operation{requireClean, recoverPolicy, requireClean}) {
				t.Fatalf("sessions=%v remaining=%d err=%v", ops, s.mask, err)
			}
		})
	}
}

func TestRecoveryStopsOnCancellationDuringInspection(t *testing.T) {
	stages := []string{"begin", "read0", "read1", "read2"}
	for i, stage := range stages {
		t.Run(stage, func(t *testing.T) {
			ctx, cancel := context.WithCancel(t.Context())
			defer cancel()
			s := &simulatedStore{mask: 7, after: func(op string) {
				if op == stage {
					cancel()
				}
			}}
			err := transact(ctx, s, recoverPolicy)
			want := append(stages[:i+1:i+1], "abort")
			if !errors.Is(err, context.Canceled) || s.mask != 7 || !reflect.DeepEqual(s.calls, want) {
				t.Fatalf("remaining=%d calls=%v err=%v", s.mask, s.calls, err)
			}
		})
	}
}
