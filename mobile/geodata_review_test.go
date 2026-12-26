//go:build geo_review && velum_overlay

package main

import (
	"bytes"
	"encoding/json"
	"io"
	"os"
	"path/filepath"
	"reflect"
	"slices"
	"strings"
	"testing"

	"velum/daemon/geodata"
	"velum/daemon/profile"
)

// Use the same offline <commit>/geo/... tree as daemon/geodata. Only the
// disposable Android cache is modified. No service is started.
func TestMobileReviewedSnapshots(t *testing.T) {
	dir := os.Getenv("VELUM_GEO_SNAPSHOTS")
	if !filepath.IsAbs(dir) {
		t.Fatal("set VELUM_GEO_SNAPSHOTS to an absolute directory containing <commit>/geo/...")
	}
	root, err := os.OpenRoot(dir)
	if err != nil {
		t.Fatal(err)
	}
	defer root.Close()
	base := t.TempDir()
	if err := os.Mkdir(geoDir(base), 0700); err != nil {
		t.Fatal(err)
	}
	settings := profile.ConnectionSettings{Mode: "tun", RouteMode: "rules"}
	var routeIDs, dnsIDs []string
	want := make(map[string]geodata.Set)
	for _, entry := range geodata.Catalog() {
		kind, name, _ := strings.Cut(entry.ID, ":")
		path := filepath.Join(entry.Version, "geo", kind, name+".json")
		info, err := root.Lstat(path)
		if err != nil || !info.Mode().IsRegular() || info.Size() != int64(entry.Size) {
			t.Fatalf("invalid snapshot for %s: %v", entry.ID, err)
		}
		file, err := root.Open(path)
		if err != nil {
			t.Fatal(err)
		}
		data, err := io.ReadAll(io.LimitReader(file, geodata.MaxSize+1))
		file.Close()
		if err != nil {
			t.Fatal(err)
		}
		set, err := geodata.Parse(entry.ID, data)
		if err != nil {
			t.Fatalf("%s: %v", entry.ID, err)
		}
		want[entry.ID] = set
		// Follow the same offline request as Android. No direct fixture
		// writes to the app cache, no downloader or remote inventory.
		payload, err := json.Marshal(map[string]any{"id": entry.ID, "data": data})
		if err != nil {
			t.Fatal(err)
		}
		receipt, err := importGeodata(t.Context(), base, payload)
		if err != nil {
			t.Fatalf("offline import %s: %v", entry.ID, err)
		}
		var got struct {
			Entries []struct {
				ID, InstalledVersion, InstalledSHA256 string
				Installed                             bool
			}
		}
		if err := json.Unmarshal(receipt, &got); err != nil {
			t.Fatal(err)
		}
		found := 0
		for _, row := range got.Entries {
			if row.ID == entry.ID && row.Installed && row.InstalledVersion == entry.Version && row.InstalledSHA256 == entry.SHA256 {
				found++
			}
		}
		if found != 1 {
			t.Fatalf("no unique installation receipt for %s", entry.ID)
		}
		settings.Rules = append(settings.Rules, profile.RouteRule{Type: kind, Value: name, Action: "direct"})
		routeIDs = append(routeIDs, entry.ID)
		if kind == "geosite" {
			dnsIDs = append(dnsIDs, entry.ID)
		}
	}
	body, err := json.Marshal(request{URI: "socks5://example.org:1080", Settings: settings})
	if err != nil {
		t.Fatal(err)
	}
	cfg, bridge, err := prepareSession(body, "192.0.2.1", base)
	if err != nil || bridge != nil {
		bridge.close()
		t.Fatalf("native preparation failed: %v", err)
	}

	checkMobileGeoRules(t, cfg, routeIDs, dnsIDs, want)

	// A failed reload must not produce a replacement. The previous config
	// must still construct a service without consulting the corrupted cache.
	for _, id := range []string{"geosite:riot", "geosite:xbox"} {
		entry, ok := geodata.Lookup(id)
		if !ok {
			t.Fatalf("missing %s", id)
		}
		path := filepath.Join(geoDir(base), entry.SHA256+".json")
		data, err := os.ReadFile(path)
		if err != nil {
			t.Fatal(err)
		}
		// Keep the JSON valid and the size unchanged while invalidating the digest.
		corrupt := bytes.Clone(data)
		i := bytes.IndexByte(corrupt, ' ')
		if i < 0 {
			t.Fatalf("no whitespace to mutate in %s", id)
		}
		corrupt[i] = '\t'
		if err := os.WriteFile(path, corrupt, 0600); err != nil {
			t.Fatal(err)
		}
		next, bridge, err := prepareSession(body, "192.0.2.1", base)
		bridge.close()
		if err == nil || !strings.Contains(err.Error(), id) || next != "" || bridge != nil {
			t.Fatalf("expected rejection of corrupted %s before handover, got %v", id, err)
		}
		if err := os.WriteFile(path, data, 0600); err != nil {
			t.Fatal(err)
		}
	}
	if err := os.RemoveAll(geoDir(base)); err != nil {
		t.Fatal(err)
	}
	if err := setupPlatform(base); err != nil {
		t.Fatal(err)
	}
	box, _, err := newMobileService(cfg, &androidPlatform{fd: -1})
	if err != nil {
		t.Fatal(err)
	}
	box.Close()
}

func checkMobileGeoRules(t *testing.T, cfg string, routeIDs, dnsIDs []string, want map[string]geodata.Set) {
	t.Helper()
	type selector struct {
		IDs []string `json:"rule_set"`
	}
	var config struct {
		Route struct {
			Rules []selector
			Sets  []struct {
				Type, Tag string
				Rules     []geodata.Set
			} `json:"rule_set"`
		}
		DNS struct{ Rules []selector }
	}
	if err := json.Unmarshal([]byte(cfg), &config); err != nil {
		t.Fatal(err)
	}
	ids := func(rules []selector) []string {
		var result []string
		for _, rule := range rules {
			result = append(result, rule.IDs...)
		}
		return result
	}
	if !slices.Equal(ids(config.Route.Rules), routeIDs) || !slices.Equal(ids(config.DNS.Rules), dnsIDs) {
		t.Fatal("Android route or DNS rules lost or reordered Geo selectors")
	}
	if len(config.Route.Sets) != len(routeIDs) {
		t.Fatalf("got %d inline sets, want %d", len(config.Route.Sets), len(routeIDs))
	}
	for i, set := range config.Route.Sets {
		id := routeIDs[i]
		if set.Type != "inline" || set.Tag != id || len(set.Rules) != 1 || !reflect.DeepEqual(set.Rules[0], want[id]) {
			t.Fatalf("wrong Android inline set for %s", id)
		}
	}
}
