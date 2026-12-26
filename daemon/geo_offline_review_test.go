//go:build geo_review

package main

import (
	"bytes"
	"encoding/json"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"reflect"
	"testing"

	"velum/daemon/geodata"
	"velum/daemon/profile"
)

// Use the same independently reviewed snapshots as geodata.TestReviewedSnapshots.
// Exercise the HTTP handler in memory, without a listener or a running VPN.
func TestReviewedOfflineGeoImport(t *testing.T) {
	dir := os.Getenv("VELUM_GEO_SNAPSHOTS")
	if !filepath.IsAbs(dir) {
		t.Fatal("set VELUM_GEO_SNAPSHOTS to an absolute directory containing <commit>/geo/...")
	}
	root, err := os.OpenRoot(dir)
	if err != nil {
		t.Fatal(err)
	}
	defer root.Close()

	settings := func() ConnectionSettings {
		return ConnectionSettings{RouteMode: "rules", Rules: []RouteRule{
			{Type: "geoip", Value: "ru", Action: "direct"},
			{Type: "geosite", Value: "epicgames", Action: "proxy"},
		}}
	}
	s := service{
		token: "fixture", geoDir: filepath.Join(t.TempDir(), "geo"),
		state: "connected", activeProfile: "fixture", controlGeneration: 7,
		desired: &ConnectRequest{Settings: settings()},
	}
	request := func(method, path string, body []byte, want int) []byte {
		t.Helper()
		r := httptest.NewRequest(method, path, bytes.NewReader(body))
		r.Header.Set("Authorization", "Bearer fixture")
		r.Header.Set("Content-Type", "application/json")
		w := httptest.NewRecorder()
		s.handler(w, r)
		if w.Code != want || w.Header().Get("Cache-Control") != "no-store" {
			t.Fatalf("%s %s: got %d, want %d with no-store", method, path, w.Code, want)
		}
		if s.state != "connected" || s.activeProfile != "fixture" || s.controlGeneration != 7 ||
			!reflect.DeepEqual(s.desired, &ConnectRequest{Settings: settings()}) {
			t.Fatal("geodata request changed the active connection or desired settings")
		}
		return w.Body.Bytes()
	}

	type item struct {
		geodata.Entry
		Installed, UpdateAvailable                    bool
		InstalledVersion, InstalledSHA256, LocalError string
	}
	var expected []item
	for _, entry := range geodata.Catalog() {
		expected = append(expected, item{Entry: entry})
	}
	checkInventory := func(body []byte) {
		t.Helper()
		var result struct{ Entries []item }
		if err := json.Unmarshal(body, &result); err != nil {
			t.Fatal(err)
		}
		if len(result.Entries) != len(expected) {
			t.Fatalf("inventory has %d entries, want %d", len(result.Entries), len(expected))
		}
		for i, got := range result.Entries {
			if got != expected[i] {
				t.Fatalf("inventory got %+v, want %+v", got, expected[i])
			}
		}
	}
	readInventory := func() {
		t.Helper()
		checkInventory(request(http.MethodGet, "/v1/geodata", nil, http.StatusOK))
	}
	readInventory()
	var wantSets []any
	for _, rule := range settings().Rules {
		id := rule.Type + ":" + rule.Value
		entry, ok := geodata.Lookup(id)
		if !ok {
			t.Fatalf("missing catalog pin for %s", id)
		}
		file, err := root.Open(filepath.Join(entry.Version, "geo", rule.Type, rule.Value+".json"))
		if err != nil {
			t.Fatal(err)
		}
		raw, err := io.ReadAll(io.LimitReader(file, int64(entry.Size)+1))
		file.Close()
		if err != nil {
			t.Fatal(err)
		}
		set, err := geodata.Parse(id, raw)
		if err != nil {
			t.Fatal(err)
		}
		wantSets = append(wantSets, map[string]any{"type": "inline", "tag": id, "rules": []geodata.Set{set}})
		post := func(data []byte, status int) []byte {
			t.Helper()
			body, err := json.Marshal(map[string]any{"id": id, "data": data})
			if err != nil {
				t.Fatal(err)
			}
			return request(http.MethodPost, "/v1/geodata/import", body, status)
		}
		// Keep size and JSON semantics intact while invalidating the digest.
		corrupt := bytes.Replace(raw, []byte("\n"), []byte("\t"), 1)
		if bytes.Equal(raw, corrupt) || !json.Valid(corrupt) {
			t.Fatalf("cannot mutate whitespace in %s", id)
		}
		post(corrupt, http.StatusBadGateway)
		readInventory()
		for i, current := range expected {
			if current.ID == id {
				expected[i] = item{Entry: entry, Installed: true, InstalledVersion: entry.Version, InstalledSHA256: entry.SHA256}
			}
		}
		checkInventory(post(raw, http.StatusOK))
		readInventory()
		checkInventory(post(raw, http.StatusOK))
		post(corrupt, http.StatusBadGateway)
		readInventory()
	}

	next := settings()
	if err := next.LoadGeo(t.Context(), s.geoDir); err != nil {
		t.Fatal(err)
	}
	cfg, err := profile.BuildConfigWithOutbound(map[string]any{"tag": "proxy"}, false, "", next)
	if err != nil {
		t.Fatal(err)
	}
	if !reflect.DeepEqual(cfg["route"].(map[string]any)["rule_set"], wantSets) {
		t.Fatal("compiled rules do not match both reviewed datasets")
	}
}
