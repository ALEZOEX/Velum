//go:build linux

package main

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"io"
	"os"
	"os/exec"
	"strconv"
	"strings"
	"time"

	"golang.org/x/sys/unix"
)

// Interactive verification is a read-only request. Never run nft while polling
// status. A second request must not queue behind a slow kernel dump.
var guardInspection = make(chan struct{}, 1)

// Handover checks are serialized by the lifecycle owner and do not contend
// with the interactive inspection slot. A busy GUI must not veto a switch.
// Bind the actual table to the exact record used for endpoint validation.
func requireGuardTable(ctx context.Context, expected *guardRecord, read func(context.Context) (string, error), reload func(string, string) (*guardRecord, error)) error {
	ctx, cancel := context.WithTimeout(ctx, 1500*time.Millisecond)
	defer cancel()
	if err := ctx.Err(); err != nil {
		return err
	}
	receipt, err := read(ctx)
	if ctx.Err() != nil || err != nil {
		return errors.New("не удалось проверить таблицу сетевого фильтра")
	}
	if receipt == "" || receipt != expected.Active.Receipt {
		return errors.New("таблица сетевого фильтра не совпадает с журналом")
	}
	actual, err := reload(expected.Namespace, expected.Boot)
	if err != nil || actual == nil || actual.Checksum != expected.Checksum {
		return errors.New("настройки сетевого фильтра изменились во время проверки")
	}
	return ctx.Err()
}

func verifyTUNGuard(ctx context.Context) (string, string) {
	ctx, cancel := context.WithTimeout(ctx, 1500*time.Millisecond)
	defer cancel()
	return inspectGuard(ctx, guardInspection, tunGuardSnapshot, readGuardReceipt)
}

func inspectGuard(ctx context.Context, gate chan struct{}, snapshot func() (string, *guardRecord), read func(context.Context) (string, error)) (string, string) {
	select {
	case gate <- struct{}{}:
	default:
		return "unconfirmed", "unavailable"
	}
	// Netlink already uses private sockets with their own timeouts. Bound
	// HTTP latency independently, retaining the gate until the reader exits.
	type observation struct{ state, filter string }
	done := make(chan observation, 1)
	go func() {
		defer func() { <-gate }()
		state, filter := compareGuard(ctx, snapshot, read)
		done <- observation{state, filter}
	}()
	select {
	case result := <-done:
		if ctx.Err() == nil {
			return result.state, result.filter
		}
	case <-ctx.Done():
	}
	return "unconfirmed", "unavailable"
}

func compareGuard(ctx context.Context, snapshot func() (string, *guardRecord), read func(context.Context) (string, error)) (string, string) {
	if ctx.Err() != nil {
		return "unconfirmed", "unavailable"
	}
	state, before := snapshot()
	if ctx.Err() != nil {
		return "unconfirmed", "unavailable"
	}
	if before == nil || state == "unconfirmed" {
		return state, "unconfirmed"
	}
	digest, err := read(ctx)
	if ctx.Err() != nil {
		return "unconfirmed", "unavailable"
	}
	// Even a failed nft read can race with a policy change or TUN loss.
	// Revalidate the route state before reporting it alongside any result.
	now, after := snapshot()
	if after == nil || state != now || before.Checksum != after.Checksum || ctx.Err() != nil {
		return "unconfirmed", "unconfirmed"
	}
	if err != nil {
		return state, "unavailable"
	}
	if digest != before.Active.Receipt {
		return state, "mismatch"
	}
	return state, "match"
}

const guardListingLimit = 128 << 10

var errGuardListing = errors.New("unverified filter listing")

type guardOutput struct{ buf bytes.Buffer }

func (w *guardOutput) Write(p []byte) (int, error) {
	if len(p) > guardListingLimit-w.buf.Len() {
		return 0, errGuardListing
	}
	return w.buf.Write(p)
}

func readGuardReceipt(ctx context.Context) (string, error) {
	for _, path := range []string{"/usr/sbin/nft", "/usr/bin/nft"} {
		var out guardOutput
		cmd := exec.CommandContext(ctx, path, "-jan", "list", "table", "inet", "velum_guard")
		cmd.Env = []string{"PATH=/usr/sbin:/usr/bin:/sbin:/bin", "LC_ALL=C"}
		cmd.WaitDelay = 200 * time.Millisecond
		cmd.Stdout = &out
		err := cmd.Run()
		if errors.Is(err, os.ErrNotExist) {
			continue
		}
		if err != nil || ctx.Err() != nil {
			return "", errGuardListing
		}
		return guardReceipt(out.buf.Bytes(), guardIndexLookup(ctx))
	}
	return "", errGuardListing
}

// Match Python's if_nametoindex without dumping every interface per rule.
func guardIndexLookup(ctx context.Context) func(string) (int, error) {
	cache := make(map[string]int)
	return func(name string) (int, error) {
		if ctx.Err() != nil {
			return 0, ctx.Err()
		}
		if index, ok := cache[name]; ok {
			return index, nil
		}
		req, err := unix.NewIfreq(name)
		if err != nil {
			return 0, err
		}
		fd, err := unix.Socket(unix.AF_INET, unix.SOCK_DGRAM|unix.SOCK_CLOEXEC, 0)
		if err != nil {
			return 0, err
		}
		defer unix.Close(fd)
		if err := unix.IoctlIfreq(fd, unix.SIOCGIFINDEX, req); err != nil {
			return 0, err
		}
		index := int(req.Uint32())
		cache[name] = index
		return index, nil
	}
}

// Decode the small ASCII subset emitted by the guard. Reject duplicate
// keys before any normalization and never round nft handles through float64.
func guardValue(d *json.Decoder, depth int) (any, error) {
	if depth > 32 {
		return nil, errGuardListing
	}
	t, err := d.Token()
	if err != nil {
		return nil, errGuardListing
	}
	switch v := t.(type) {
	case json.Delim:
		if v == '{' {
			m := make(map[string]any)
			for d.More() {
				k, err := guardValue(d, depth+1)
				key, ok := k.(string)
				if _, exists := m[key]; err != nil || !ok || exists {
					return nil, errGuardListing
				}
				m[key], err = guardValue(d, depth+1)
				if err != nil {
					return nil, err
				}
			}
			if end, err := d.Token(); err != nil || end != json.Delim('}') {
				return nil, errGuardListing
			}
			return m, nil
		}
		if v != '[' {
			return nil, errGuardListing
		}
		a := []any{}
		for d.More() {
			item, err := guardValue(d, depth+1)
			if err != nil {
				return nil, err
			}
			a = append(a, item)
		}
		if end, err := d.Token(); err != nil || end != json.Delim(']') {
			return nil, errGuardListing
		}
		return a, nil
	case string:
		for i := 0; i < len(v); i++ {
			if v[i] < ' ' || v[i] > '~' {
				return nil, errGuardListing
			}
		}
	case json.Number:
		if strings.ContainsAny(v.String(), ".eE") || v.String() == "-0" {
			return nil, errGuardListing
		}
	}
	return t, nil
}

// nft sometimes prints oif as the interface name instead of its numeric
// index. Only normalize the selectors normalized by velum_guard.py.
func guardSelectors(obj map[string]any, indexOf func(string) (int, error)) error {
	rule, _ := obj["rule"].(map[string]any)
	exprs, _ := rule["expr"].([]any)
	for _, raw := range exprs {
		expr, _ := raw.(map[string]any)
		match, _ := expr["match"].(map[string]any)
		left, _ := match["left"].(map[string]any)
		meta, _ := left["meta"].(map[string]any)
		right, ok := match["right"].(string)
		if len(left) != 1 || len(meta) != 1 || !ok {
			continue
		}
		switch meta["key"] {
		case "oif":
			idx, err := strconv.ParseUint(right, 10, 31)
			if err == nil {
				match["right"] = idx
			} else {
				if !guardInterface.MatchString(right) {
					return errGuardListing
				}
				n, err := indexOf(right)
				if err != nil || n <= 0 {
					return errGuardListing
				}
				match["right"] = n
			}
		case "oifgroup":
			base := 10
			if strings.HasPrefix(right, "0x") {
				right, base = right[2:], 16
			}
			n, err := strconv.ParseUint(right, base, 32)
			if err != nil {
				return errGuardListing
			}
			match["right"] = n
		}
	}
	return nil
}

func guardReceipt(data []byte, indexOf func(string) (int, error)) (string, error) {
	if len(data) > guardListingLimit {
		return "", errGuardListing
	}
	d := json.NewDecoder(bytes.NewReader(data))
	d.UseNumber()
	root, err := guardValue(d, 0)
	if _, end := d.Token(); err != nil || end != io.EOF {
		return "", errGuardListing
	}
	listing, _ := root.(map[string]any)
	entries, _ := listing["nftables"].([]any)
	if len(listing) != 1 || len(entries) < 2 {
		return "", errGuardListing
	}
	header, _ := entries[0].(map[string]any)
	meta, _ := header["metainfo"].(map[string]any)
	if len(header) != 1 || meta["json_schema_version"] != json.Number("1") {
		return "", errGuardListing
	}
	objects := entries[1:]
	for i, raw := range objects {
		obj, _ := raw.(map[string]any)
		if len(obj) != 1 {
			return "", errGuardListing
		}
		if i == 0 {
			table, _ := obj["table"].(map[string]any)
			if table["family"] != "inet" || table["name"] != "velum_guard" {
				return "", errGuardListing
			}
		}
		if err := guardSelectors(obj, indexOf); err != nil {
			return "", err
		}
	}

	// Reproduce Python json.dumps(sort_keys=True) exactly, including its
	// separators. Preserve every handle and punctuation inside strings.
	var compact bytes.Buffer
	enc := json.NewEncoder(&compact)
	enc.SetEscapeHTML(false)
	if err := enc.Encode(objects); err != nil {
		return "", errGuardListing
	}
	formatted := make([]byte, 0, compact.Len())
	quoted, escaped := false, false
	for _, c := range bytes.TrimSuffix(compact.Bytes(), []byte{'\n'}) {
		formatted = append(formatted, c)
		switch {
		case escaped:
			escaped = false
		case c == '\\':
			escaped = true
		case c == '"':
			quoted = !quoted
		case !quoted && (c == ':' || c == ','):
			formatted = append(formatted, ' ')
		}
	}
	hash := sha256.Sum256(formatted)
	return hex.EncodeToString(hash[:]), nil
}
