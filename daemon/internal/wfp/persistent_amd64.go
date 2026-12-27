package wfp

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/binary"
	"errors"
	"fmt"
	"strings"
	"unicode/utf16"
	"unsafe"
)

// Non-dynamic lab policy. The only possible operation on traffic is to block
// the probe's own app ID. No tunnel LUID, global block, or permit is accepted.
const filterIndexed = 0x40 // FWPM_FILTER_FLAG_INDEXED (classification lookup optimization)
const persistent = 1       // FWPM_FILTER_FLAG_PERSISTENT, FWPM_SUBLAYER_FLAG_PERSISTENT
const (
	subLayer = iota
	block4
	block6
	objectCount
)

type policy struct {
	keys  [objectCount]guid
	tag   [40]byte
	app   *byteBlob
	label []uint16
}

// Keys identify a single executable path across sessions. The separately
// derived journal binds this run and account. A stale generation at the same
// path must be diagnosed, never adopted, overwritten or deleted.
func newPolicy(app *byteBlob, label, owner, run string) (*policy, error) {
	if app == nil || app.size == 0 || app.size > 1<<17 || app.data == nil || label == "" || strings.IndexByte(label, 0) >= 0 || owner == "" || run == "" {
		return nil, errors.New("incomplete persistent probe identity")
	}
	p := &policy{app: app, label: utf16.Encode([]rune(label + "\x00"))}
	id := sha256.Sum256(unsafe.Slice(app.data, app.size))
	for i := range p.keys {
		d := sha256.Sum256(fmt.Appendf(nil, "velum/wfp/probe/v1/%x/%d", id, i))
		p.keys[i] = guid{binary.LittleEndian.Uint32(d[:4]), binary.LittleEndian.Uint16(d[4:6]), binary.LittleEndian.Uint16(d[6:8]), [8]byte(d[8:16])}
	}
	stamp := sha256.Sum256(fmt.Appendf(nil, "velum/wfp/probe/v1/%x/%s/%s", id, owner, run))
	copy(p.tag[:], "VELWFP01")
	copy(p.tag[8:], stamp[:])
	return p, nil
}

func (p *policy) journal() byteBlob { return byteBlob{size: uint32(len(p.tag)), data: &p.tag[0]} }
func (p *policy) layer() *subLayer0 {
	// The hosted BFE assigned 11 when asked for 1. Spread probes over
	// a middle band using the stable application identity so reopening
	// can check the exact weight. This does not reserve it. If BFE
	// remaps a collision, staged readback still aborts the transaction.
	weight := uint16(0x4000) | (p.keys[subLayer].d2 & 0x3fff)
	return &subLayer0{key: p.keys[subLayer], display: displayData{name: &p.label[0]}, flags: persistent, weight: weight, providerData: p.journal()}
}

func (p *policy) filter(slot int) *filter0 {
	layer := connect4
	if slot == block6 {
		layer = connect6
	}
	f := probeFilter(p.app, 0, layer, p.keys[subLayer], displayData{name: &p.label[0]}, false)
	f.key = p.keys[slot]
	f.flags = persistent
	f.providerData = p.journal()
	return f
}

func sameBlob(got, want *byteBlob) bool {
	return got != nil && got.data != nil && got.size == want.size &&
		bytes.Equal(unsafe.Slice(got.data, got.size), unsafe.Slice(want.data, want.size))
}

// Read only through the expected terminator. A shorter WFP string must
// stop the comparison immediately, before reading beyond its allocation.
func (p *policy) matchesName(name *uint16) bool {
	if name == nil {
		return false
	}
	for i, want := range p.label {
		if *(*uint16)(unsafe.Add(unsafe.Pointer(name), uintptr(i)*unsafe.Sizeof(*name))) != want {
			return false
		}
	}
	return true
}

// The probe never publishes a description. Accept either encoding of
// an absent description without scanning or logging foreign text.
func hasDescription(d displayData) bool {
	return d.description != nil && *d.description != 0
}

func (p *policy) matchesLayer(l *subLayer0) bool {
	want := p.layer()
	return l != nil && l.key == want.key && l.flags == persistent && l.provider == nil &&
		l.weight == want.weight && p.matchesName(l.display.name) && !hasDescription(l.display) &&
		sameBlob(&l.providerData, &want.providerData)
}

// Diagnose readback at the check that rejected it. Never print the App ID,
// provider data, context contents or GUIDs from an unrecognized object.
func (p *policy) checkFilter(slot int, f *filter0) error {
	want := p.filter(slot)
	switch {
	case f == nil:
		return errors.New("missing filter")
	case f.key != want.key:
		return errors.New("filterKey mismatch")
	case !p.matchesName(f.display.name):
		return errors.New("filter display name mismatch")
	case hasDescription(f.display):
		return errors.New("unexpected filter description")
	case f.layer != want.layer:
		return errors.New("layerKey mismatch")
	case f.subLayer != want.subLayer:
		return errors.New("subLayerKey mismatch")
	case f.flags&^filterIndexed != persistent:
		// Hosted BFE returned PERSISTENT | INDEXED. Only indexing may differ.
		return fmt.Errorf("unexpected flags %#x", f.flags)
	case f.provider != nil:
		return errors.New("unexpected providerKey")
	case !sameBlob(&f.providerData, &want.providerData):
		return fmt.Errorf("providerData mismatch (size %d)", f.providerData.size)
	case f.action.kind != actionBlock:
		return fmt.Errorf("unexpected action.type %#x", f.action.kind)
	case f.action.filterType != (guid{}):
		return errors.New("action.filterType mismatch")
	case f.context[0] != 0:
		// Only rawContext is defined without HAS_PROVIDER_CONTEXT.
		return errors.New("unexpected rawContext")
	case f.count != 1 || f.conditions == nil:
		return fmt.Errorf("expected one App ID condition (count %d, present %t)", f.count, f.conditions != nil)
	case f.weight.kind != fwpUint64 || f.weight.data == nil:
		return fmt.Errorf("invalid weight (type %d, present %t)", f.weight.kind, f.weight.data != nil)
	case *(*uint64)(f.weight.data) != 1:
		return errors.New("weight value mismatch")
	}
	c := f.conditions
	switch {
	case c.field != appID:
		return errors.New("App ID fieldKey mismatch")
	case c.match != matchEqual:
		return fmt.Errorf("unexpected App ID matchType %d", c.match)
	case c.value.kind != fwpByteBlob:
		return fmt.Errorf("unexpected App ID value type %d", c.value.kind)
	case !sameBlob((*byteBlob)(c.value.data), p.app):
		return errors.New("App ID value mismatch")
	}
	return nil
}

// BFE supplies filterId on readback. Only use fresh, unambiguous IDs to
// attribute drop events. They are not ownership keys for recovery.
func checkDropIDs(ids [objectCount]uint64) error {
	switch {
	case ids[block4] == 0:
		return errors.New("missing IPv4 WFP filterId")
	case ids[block6] == 0:
		return errors.New("missing IPv6 WFP filterId")
	case ids[block4] == ids[block6]:
		return errors.New("duplicate IPv4 and IPv6 WFP filterId")
	}
	return nil
}

type operation int

const (
	requireClean operation = iota
	publish
	verify
	recoverPolicy   // idempotent fallback, including after a failed publish
	removePublished // the lifecycle test must actually remove its three objects
)

type policyStore interface {
	begin() error
	// Read and verify the actual WFP owner SID and entire managed shape.
	// Only the specific NOT_FOUND status for this object may return false,nil.
	lookup(slot int) (bool, error)
	add(slot int) error
	remove(slot int) error
	commit() error
	abort() error
}

// All reads precede any mutation under one BFE write transaction. The journal
// lives on all three objects in providerData, so no filesystem write can race
// the commit. An unexpected extra reference makes sublayer deletion fail and
// rolls back deletion of both blocks. Never force-remove dependencies.
func transact(ctx context.Context, s policyStore, op operation) (err error) {
	if err = ctx.Err(); err != nil {
		return err
	}
	if err = s.begin(); err != nil {
		return err
	}
	defer func() {
		if err != nil {
			err = errors.Join(err, s.abort())
		}
	}()
	found := 0
	for i := range objectCount {
		if err = ctx.Err(); err != nil {
			return err
		}
		exists, e := s.lookup(i)
		if e != nil {
			return fmt.Errorf("verify WFP object %d: %w", i, e)
		}
		if exists {
			found++
		}
	}
	if found != 0 && found != objectCount {
		return errors.New("incomplete WFP journal")
	}
	switch op {
	case requireClean, publish:
		if found != 0 {
			return errors.New("WFP probe objects already present")
		}
		if op == publish {
			for i := range objectCount {
				if err = ctx.Err(); err != nil {
					return err
				}
				if err = s.add(i); err != nil {
					return err
				}
			}
			// Reject BFE normalization we cannot verify later, while the
			// entire batch can still be rolled back without a delete.
			for i := range objectCount {
				if err = ctx.Err(); err != nil {
					return err
				}
				present, e := s.lookup(i)
				if e != nil {
					return fmt.Errorf("read back staged WFP object %d: %w", i, e)
				}
				if !present {
					return fmt.Errorf("missing staged WFP object %d", i)
				}
			}
		}
	case verify:
		if found != objectCount {
			return errors.New("WFP journal missing")
		}
	case recoverPolicy, removePublished:
		if op == removePublished && found != objectCount {
			return errors.New("published WFP journal missing before removal")
		}
		for i := found - 1; i >= 0; i-- {
			if err = ctx.Err(); err != nil {
				return err
			}
			if err = s.remove(i); err != nil {
				return err
			}
		}
	default:
		return errors.New("unknown WFP operation")
	}
	if err = ctx.Err(); err != nil {
		return err
	}
	return s.commit()
}

// These are operational guardrails, not a way to attest a hostile host.
func hostedRun(getenv func(string) string) (string, error) {
	for k, want := range map[string]string{
		"GITHUB_ACTIONS": "true", "GITHUB_WORKFLOW": "Windows runtime", "GITHUB_JOB": "wfp",
		"GITHUB_EVENT_NAME": "push", "GITHUB_REF": "refs/heads/main",
		"RUNNER_ENVIRONMENT": "github-hosted", "RUNNER_OS": "Windows", "RUNNER_ARCH": "X64",
		"VELUM_WFP_TEST_VM": "disposable-hosted",
	} {
		if getenv(k) != want {
			return "", errors.New("WFP probe restricted to disposable Windows runtime CI")
		}
	}
	id, attempt := getenv("GITHUB_RUN_ID"), getenv("GITHUB_RUN_ATTEMPT")
	for _, n := range []string{id, attempt} {
		if len(n) == 0 || len(n) > 20 || n[0] == '0' {
			return "", errors.New("invalid WFP CI generation")
		}
		for _, c := range n {
			if c < '0' || c > '9' {
				return "", errors.New("invalid WFP CI generation")
			}
		}
	}
	return id + "/" + attempt, nil
}

// Include the image in the stamp, never in the discovery keys. A different
// build at the same path must see the old objects and refuse to claim them.
func hostedGeneration(run string, image [32]byte) string {
	return fmt.Sprintf("hosted/v2/%s/%x", run, image)
}
