package wfp

import (
	"context"
	"errors"
	"fmt"
	"reflect"
	"sync"
	"testing"
	"unsafe"
)

type fakeEngine struct {
	events  []string
	fail    map[string]error
	layer   *subLayer0
	filters []*filter0
	after   func(string)
}

func (e *fakeEngine) record(name string) error {
	e.events = append(e.events, name)
	if e.after != nil {
		e.after(name)
	}
	return e.fail[name]
}
func (e *fakeEngine) begin() error                   { return e.record("begin") }
func (e *fakeEngine) addSubLayer(l *subLayer0) error { e.layer = l; return e.record("layer") }
func (e *fakeEngine) addFilter(f *filter0) error {
	e.filters = append(e.filters, f)
	return e.record(fmt.Sprintf("filter%d", len(e.filters)))
}
func (e *fakeEngine) commit() error { return e.record("commit") }
func (e *fakeEngine) abort() error  { return e.record("abort") }
func (e *fakeEngine) close() error  { return e.record("close") }

const testLUID = uint64(0x35000123000000)

var testKey = guid{d1: 42}
var fixture = byteBlob{size: 2, data: &[]byte{'x', 0}[0]}
var label = uint16('x')

func TestDualStackApplicationOnlyPolicy(t *testing.T) {
	session := probeSession(&label)
	if session.flags != 1 || session.key != (guid{}) || session.waitMS == 0 || session.display.name != &label {
		t.Fatal("expected a fresh dynamic session with a bounded transaction wait")
	}
	ctx, cancel := context.WithCancel(t.Context())
	e := new(fakeEngine)
	g, err := install(ctx, e, &fixture, testLUID, testKey, &label)
	if err != nil {
		t.Fatal(err)
	}
	defer g.Close()
	cancel() // Ending setup or losing the core must never own session teardown.
	if !reflect.DeepEqual(e.events, []string{"begin", "layer", "filter1", "filter2", "filter3", "filter4", "commit"}) {
		t.Fatalf("unexpected transaction: %v", e.events)
	}
	if e.layer.key != testKey || e.layer.flags != 0 || e.layer.provider != nil || e.layer.display.name != &label {
		t.Fatal("foreign or persistent sublayer")
	}
	for i, f := range e.filters {
		if f.layer != []guid{connect4, connect4, connect6, connect6}[i] || f.subLayer != testKey ||
			f.flags != 0 || f.provider != nil || f.key != (guid{}) || f.weight.kind != fwpUint64 {
			t.Fatalf("wrong scope or override policy on filter %d", i)
		}
		conditions := unsafe.Slice(f.conditions, f.count)
		if len(conditions) == 0 || conditions[0].field != appID || conditions[0].match != matchEqual ||
			conditions[0].value.kind != fwpByteBlob || (*byteBlob)(conditions[0].value.data) != &fixture {
			t.Fatalf("application scope missing on filter %d", i)
		}
		weight := *(*uint64)(f.weight.data)
		if i%2 == 0 {
			if len(conditions) != 1 || f.action.kind != actionBlock || weight != 1 {
				t.Fatal("missing app-wide fallback block")
			}
		} else if len(conditions) != 2 || f.action.kind != actionPermit || weight != 2 ||
			conditions[1].field != localInterface || conditions[1].match != matchEqual ||
			conditions[1].value.kind != fwpUint64 || *(*uint64)(conditions[1].value.data) != testLUID {
			t.Fatal("permit is not bound to the tunnel LUID")
		}
	}
	var wg sync.WaitGroup
	for range 24 {
		wg.Add(1)
		go func() {
			defer wg.Done()
			if err := g.Close(); err != nil {
				t.Error(err)
			}
		}()
	}
	wg.Wait()
	if len(e.events) != 8 || e.events[7] != "close" {
		t.Fatalf("session ownership lost: %v", e.events)
	}
}

func TestAtomicRollback(t *testing.T) {
	stages := []string{"begin", "layer", "filter1", "filter2", "filter3", "filter4", "commit"}
	for i, stage := range stages {
		t.Run(stage, func(t *testing.T) {
			want := errors.New("BFE rejected operation")
			e := &fakeEngine{fail: map[string]error{stage: want}}
			g, err := install(t.Context(), e, &fixture, testLUID, testKey, &label)
			if g != nil || !errors.Is(err, want) {
				t.Fatalf("unexpected result: %v", err)
			}
			events := append([]string{}, stages[:i+1]...)
			if stage != "begin" {
				events = append(events, "abort")
			}
			events = append(events, "close")
			if !reflect.DeepEqual(events, e.events) {
				t.Fatalf("got %v, want %v", e.events, events)
			}
		})
	}
}

func TestCancelBeforeCommitAndRetryFailedCleanup(t *testing.T) {
	ctx, cancel := context.WithCancel(t.Context())
	defer cancel()
	abortErr, closeErr := errors.New("abort failed"), errors.New("close failed")
	e := &fakeEngine{
		after: func(s string) {
			if s == "filter4" {
				cancel()
			}
		},
		fail: map[string]error{"abort": abortErr, "close": closeErr},
	}
	g, err := install(ctx, e, &fixture, testLUID, testKey, &label)
	if g == nil || !errors.Is(err, context.Canceled) || !errors.Is(err, abortErr) || !errors.Is(err, closeErr) {
		t.Fatal("lost cleanup ownership or original failure")
	}
	if !reflect.DeepEqual(e.events, []string{"begin", "layer", "filter1", "filter2", "filter3", "filter4", "abort", "close"}) {
		t.Fatalf("unexpected cancellation handling: %v", e.events)
	}
	delete(e.fail, "close")
	if g.Close() != nil || g.Close() != nil || len(e.events) != 9 {
		t.Fatal("close retry failed")
	}
}

func TestNoTransactionWithInvalidScope(t *testing.T) {
	for _, tc := range []struct {
		app  *byteBlob
		luid uint64
		key  guid
		name *uint16
	}{
		{nil, testLUID, testKey, &label},
		{&byteBlob{}, testLUID, testKey, &label},
		{&byteBlob{size: 8}, testLUID, testKey, &label},
		{&fixture, 0, testKey, &label},
		{&fixture, testLUID, guid{}, &label},
		{&fixture, testLUID, testKey, nil},
	} {
		e := new(fakeEngine)
		if g, err := install(t.Context(), e, tc.app, tc.luid, tc.key, tc.name); g != nil || err == nil ||
			!reflect.DeepEqual(e.events, []string{"close"}) {
			t.Fatalf("unexpected scope: %v", e.events)
		}
	}
}

// Sizes and offsets from sizeof/offsetof with x86_64-w64-mingw32-gcc,
// fwpmu.h. Wrong union alignment would silently alter the filter conditions.
func TestWindowsX64Layout(t *testing.T) {
	for name, pair := range map[string][2]uintptr{
		"session":           {unsafe.Sizeof(session0{}), 72},
		"session.flags":     {unsafe.Offsetof(session0{}.flags), 32},
		"session.timeout":   {unsafe.Offsetof(session0{}.waitMS), 36},
		"sublayer":          {unsafe.Sizeof(subLayer0{}), 72},
		"sublayer.flags":    {unsafe.Sizeof(subLayer0{}.flags), 4},
		"sublayer.provider": {unsafe.Offsetof(subLayer0{}.provider), 40},
		"sublayer.data":     {unsafe.Offsetof(subLayer0{}.providerData), 48},
		"sublayer.weight":   {unsafe.Offsetof(subLayer0{}.weight), 64},
		"blob":              {unsafe.Sizeof(byteBlob{}), 16},
		"blob.data":         {unsafe.Offsetof(byteBlob{}.data), 8},
		"value":             {unsafe.Sizeof(value0{}), 16},
		"value.data":        {unsafe.Offsetof(value0{}.data), 8},
		"condition":         {unsafe.Sizeof(condition0{}), 40},
		"condition.match":   {unsafe.Offsetof(condition0{}.match), 16},
		"condition.value":   {unsafe.Offsetof(condition0{}.value), 24},
		"action":            {unsafe.Sizeof(action0{}), 20},
		"action.filterType": {unsafe.Offsetof(action0{}.filterType), 4},
		"filter":            {unsafe.Sizeof(filter0{}), 200},
		"filter.layer":      {unsafe.Offsetof(filter0{}.layer), 64},
		"filter.subLayer":   {unsafe.Offsetof(filter0{}.subLayer), 80},
		"filter.weight":     {unsafe.Offsetof(filter0{}.weight), 96},
		"filter.count":      {unsafe.Offsetof(filter0{}.count), 112},
		"filter.conditions": {unsafe.Offsetof(filter0{}.conditions), 120},
		"filter.action":     {unsafe.Offsetof(filter0{}.action), 128},
		"filter.context":    {unsafe.Offsetof(filter0{}.context), 152},
		"filter.id":         {unsafe.Offsetof(filter0{}.id), 176},
		"filter.effective":  {unsafe.Offsetof(filter0{}.effectiveWeight), 184},
	} {
		if pair[0] != pair[1] {
			t.Errorf("%s offset or size is %d, want %d", name, pair[0], pair[1])
		}
	}
}

func TestSetupCancelledBeforeTransaction(t *testing.T) {
	ctx, cancel := context.WithCancel(t.Context())
	cancel()
	e := new(fakeEngine)
	g, err := install(ctx, e, &fixture, testLUID, testKey, &label)
	if g != nil || !errors.Is(err, context.Canceled) || !reflect.DeepEqual(e.events, []string{"close"}) {
		t.Fatalf("unexpected setup on cancelled request: %v", e.events)
	}
}

func TestCancelDuringDynamicBegin(t *testing.T) {
	ctx, cancel := context.WithCancel(t.Context())
	defer cancel()
	e := &fakeEngine{after: func(stage string) {
		if stage == "begin" {
			cancel()
		}
	}}
	g, err := install(ctx, e, &fixture, testLUID, testKey, &label)
	if g != nil || !errors.Is(err, context.Canceled) ||
		!reflect.DeepEqual(e.events, []string{"begin", "abort", "close"}) {
		t.Fatalf("canceled acquisition: events=%v err=%v", e.events, err)
	}
}
