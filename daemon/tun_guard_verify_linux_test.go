//go:build linux

package main

import (
	"bytes"
	"context"
	"crypto/sha256"
	"errors"
	"fmt"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"
)

func TestGuardHandoverRequiresTheActualFilterAndSameRecord(t *testing.T) {
	expected := &guardRecord{Checksum: "first", Boot: "boot", Namespace: "net"}
	expected.Active.Receipt = "receipt"
	for _, tt := range []struct {
		name, digest, generation string
		readErr, reloadErr       bool
		cancel, pass             bool
	}{
		{name: "unchanged", digest: "receipt", generation: "first", pass: true},
		{name: "foreign writer", digest: "different", generation: "first"},
		{name: "missing table", readErr: true, generation: "first"},
		{name: "changed policy", digest: "receipt", generation: "other"},
		{name: "deleted journal", digest: "receipt"},
		{name: "unreadable journal", digest: "receipt", reloadErr: true},
		{name: "cancelled dump", digest: "receipt", generation: "first", cancel: true},
	} {
		t.Run(tt.name, func(t *testing.T) {
			ctx, cancel := context.WithCancel(t.Context())
			defer cancel()
			err := requireGuardTable(ctx, expected, func(dump context.Context) (string, error) {
				if _, ok := dump.Deadline(); !ok {
					t.Fatal("unbounded nft query")
				}
				if tt.cancel {
					cancel()
				}
				if tt.readErr {
					return "", errors.New("private listing")
				}
				return tt.digest, nil
			}, func(ns, boot string) (*guardRecord, error) {
				if ns != expected.Namespace || boot != expected.Boot {
					t.Fatal("different boot or namespace")
				}
				if tt.reloadErr {
					return nil, errors.New("private journal")
				}
				if tt.generation == "" {
					return nil, nil
				}
				return &guardRecord{Checksum: tt.generation}, nil
			})
			if (err == nil) != tt.pass || err != nil && strings.Contains(err.Error(), "private") {
				t.Fatalf("unexpected handover result: %v", err)
			}
		})
	}
}

func TestGuardReceiptRejectsAmbiguousListings(t *testing.T) {
	const table = `{"table":{"name":"velum_guard","handle":9007199254740993,"family":"inet","comment":"a:b, c\\\"x"}}`
	const valid = `{"nftables":[{"metainfo":{"json_schema_version":1}},` + table + `]}`
	const expected = `[{"table": {"comment": "a:b, c\\\"x", "family": "inet", "handle": 9007199254740993, "name": "velum_guard"}}]`
	digest, err := guardReceipt([]byte(valid), nil)
	if err != nil || digest != fmt.Sprintf("%x", sha256.Sum256([]byte(expected))) {
		t.Fatalf("receipt lost punctuation or handle precision: %s %v", digest, err)
	}
	for name, input := range map[string]string{
		"wrong-table":  strings.Replace(valid, "velum_guard", "test", 1),
		"wrong-family": strings.Replace(valid, "inet", "ip", 1),
		"duplicate":    strings.Replace(valid, `"name"`, `"name":"test","name"`, 1),
		"new-schema":   strings.Replace(valid, `"json_schema_version":1`, `"json_schema_version":2`, 1),
		"unknown-root": strings.Replace(valid, `{"nftables"`, `{"other":{},"nftables"`, 1),
		"empty":        `{"nftables":[]}`,
		"float":        strings.Replace(valid, "9007199254740993", "12.5", 1),
		"truncated":    valid[:len(valid)-1],
		"trailing":     valid + "null",
		"nested":       strings.Repeat("[", 34) + valid + strings.Repeat("]", 34),
		"oversize":     valid + strings.Repeat(" ", guardListingLimit),
		"control":      strings.Replace(valid, "a:b", `a\u0000b`, 1),
	} {
		t.Run(name, func(t *testing.T) {
			if _, err := guardReceipt([]byte(input), nil); err == nil {
				t.Fatal("accepted ambiguous listing")
			}
		})
	}
	var out guardOutput
	if n, err := out.Write(bytes.Repeat([]byte{'a'}, guardListingLimit)); n != guardListingLimit || err != nil {
		t.Fatal("lost in-bounds output")
	}
	if _, err := out.Write([]byte("more")); err == nil || out.buf.Len() != guardListingLimit {
		t.Fatal("accepted excess output")
	}
}

func TestGuardReceiptSelectors(t *testing.T) {
	const raw = `{"nftables":[{"metainfo":{"json_schema_version":1}},{"table":{"name":"velum_guard","family":"inet"}},{"rule":{"expr":[{"match":{"left":{"meta":{"key":"oif"}},"op":"==","right":"lab0"}}]}}]}`
	index := func(name string) (int, error) {
		if name != "lab0" {
			return 0, errors.New("unknown name")
		}
		return 41, nil
	}
	base, err := guardReceipt([]byte(raw), index)
	if err != nil {
		t.Fatal(err)
	}
	for _, right := range []string{"41", `"041"`} {
		got, err := guardReceipt([]byte(strings.Replace(raw, `"lab0"`, right, 1)), index)
		if got != base || err != nil {
			t.Fatalf("failed to normalize index %s", right)
		}
	}
	unknown := strings.Replace(raw, "lab0", "removed", 1)
	if _, err := guardReceipt([]byte(unknown), index); err == nil {
		t.Fatal("resolved a vanished interface")
	}
	other := strings.Replace(unknown, "oif", "oifname", 1)
	if got, err := guardReceipt([]byte(other), index); err != nil || got == base {
		t.Fatal("unexpected substitution of a name selector")
	}
}

func TestGuardVerificationRequiresStableSnapshots(t *testing.T) {
	for _, tc := range []struct {
		name, first, last, checksum, actual, state, filter string
	}{
		{"absent", "absent", "", "", "", "absent", "unconfirmed"},
		{"pending", "unconfirmed", "", "", "", "unconfirmed", "unconfirmed"},
		{"active", "selected", "selected", "a", "saved", "selected", "match"},
		{"link gone", "stale", "stale", "a", "saved", "stale", "match"},
		{"different rules", "pinned", "pinned", "a", "different", "pinned", "mismatch"},
		{"reader unavailable with stable routes", "selected", "selected", "a", "", "selected", "unavailable"},
		{"reader unavailable during TUN loss", "selected", "stale", "a", "", "unconfirmed", "unconfirmed"},
		{"reader unavailable during policy change", "selected", "selected", "b", "", "unconfirmed", "unconfirmed"},
		{"reader unavailable with missing routes", "selected", "unconfirmed", "", "", "unconfirmed", "unconfirmed"},
		{"replaced", "selected", "selected", "b", "saved", "unconfirmed", "unconfirmed"},
		{"deleted", "pinned", "absent", "", "saved", "unconfirmed", "unconfirmed"},
		{"new session", "selected", "stale", "a", "saved", "unconfirmed", "unconfirmed"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			count := 0
			snapshot := func() (string, *guardRecord) {
				count++
				record := &guardRecord{Checksum: "a"}
				record.Active.Receipt = "saved"
				if count == 1 {
					if tc.first == "absent" || tc.first == "unconfirmed" {
						return tc.first, nil
					}
					return tc.first, record
				}
				if tc.checksum == "" {
					return tc.last, nil
				}
				record.Checksum = tc.checksum
				return tc.last, record
			}
			state, filter := compareGuard(t.Context(), snapshot, func(context.Context) (string, error) {
				if tc.first == "absent" || tc.first == "unconfirmed" {
					t.Fatal("queried nft without a confirmed active journal")
				}
				if tc.actual == "" {
					return "", errors.New("failed")
				}
				return tc.actual, nil
			})
			if state != tc.state || filter != tc.filter {
				t.Fatalf("got (%s, %s)", state, filter)
			}
		})
	}
}

func TestGuardCancellationDuringReadDiscardsSelectedRoutes(t *testing.T) {
	ctx, cancel := context.WithCancel(t.Context())
	defer cancel()
	snapshot := func() (string, *guardRecord) {
		if ctx.Err() != nil {
			t.Fatal("started a second route dump after cancellation")
		}
		return "selected", &guardRecord{Checksum: "a"}
	}
	state, filter := compareGuard(ctx, snapshot, func(context.Context) (string, error) {
		cancel()
		return "", ctx.Err()
	})
	if state != "unconfirmed" || filter != "unavailable" {
		t.Fatalf("cancel published %s/%s", state, filter)
	}
}

func TestGuardCancellationBoundsPendingReaders(t *testing.T) {
	gate := make(chan struct{}, 1)
	started, release, returned := make(chan struct{}), make(chan struct{}), make(chan struct{})
	ctx, cancel := context.WithCancel(t.Context())
	defer cancel()
	defer close(release)
	go func() {
		defer close(returned)
		state, filter := inspectGuard(ctx, gate, func() (string, *guardRecord) {
			close(started)
			<-release
			return "pinned", &guardRecord{}
		}, func(context.Context) (string, error) {
			t.Error("queried nft after cancellation")
			return "", nil
		})
		if state != "unconfirmed" || filter != "unavailable" {
			t.Errorf("cancel published %s/%s", state, filter)
		}
	}()
	<-started
	cancel()
	select {
	case <-returned:
	case <-time.After(3 * time.Second):
		t.Fatal("HTTP waiter blocked by netlink reader")
	}
	if state, filter := inspectGuard(t.Context(), gate, nil, nil); state != "unconfirmed" || filter != "unavailable" {
		t.Fatal("second reader entered during cancellation")
	}
}

func TestGuardVerifyReadOnlyAPI(t *testing.T) {
	s := &service{token: "test"}
	guardInspection <- struct{}{}
	defer func() { <-guardInspection }()
	for _, tc := range []struct {
		method, token string
		status        int
	}{
		{"GET", "", 401}, {"DELETE", "Bearer test", 405}, {"POST", "Bearer test", 405}, {"GET", "Bearer test", 200},
	} {
		r := httptest.NewRequest(tc.method, "/v1/guard/verify", nil)
		r.Header.Set("Authorization", tc.token)
		w := httptest.NewRecorder()
		s.handler(w, r)
		if w.Code != tc.status || w.Header().Get("Cache-Control") != "no-store" {
			t.Fatalf("unexpected %s response: %d", tc.method, w.Code)
		}
		if w.Code == http.StatusOK && strings.TrimSpace(w.Body.String()) != `{"filter":"unavailable","state":"unconfirmed"}` {
			t.Fatal("busy reader leaked details or reported verification")
		}
	}
}
