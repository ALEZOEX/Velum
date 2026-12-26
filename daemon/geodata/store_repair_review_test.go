//go:build geo_review

package geodata_test

import (
	"bytes"
	"encoding/json"
	"io"
	"os"
	"path/filepath"
	"reflect"
	"strings"
	"testing"

	"velum/daemon/geodata"
	"velum/daemon/profile"
)

func TestReviewedOfflineCacheRepair(t *testing.T) {
	root, err := os.OpenRoot(os.Getenv("VELUM_GEO_SNAPSHOTS"))
	if err != nil {
		t.Fatal(err)
	}
	defer root.Close()
	ctx := t.Context()
	dir := filepath.Join(t.TempDir(), "cache")
	store, err := geodata.New(dir)
	if err != nil {
		t.Fatal(err)
	}

	// The app submits one ImportRequest per file in an offline bundle.
	catalog := geodata.Catalog()
	requests := make([][]byte, len(catalog))
	for i, entry := range catalog {
		name := filepath.Join(entry.Version, "geo", strings.Replace(entry.ID, ":", "/", 1)+".json")
		f, err := root.Open(name)
		if err != nil {
			t.Fatal(err)
		}
		raw, err := io.ReadAll(io.LimitReader(f, int64(entry.Size)+1))
		f.Close()
		if err != nil || len(raw) != entry.Size {
			t.Fatalf("%s snapshot: %v", entry.ID, err)
		}
		requests[i], err = json.Marshal(map[string]any{"id": entry.ID, "data": raw})
		if err != nil {
			t.Fatal(err)
		}
	}
	install := func() []byte {
		t.Helper()
		var result []byte
		var err error
		for i, request := range requests {
			result, err = geodata.ImportRequest(ctx, dir, request)
			if err != nil {
				t.Fatalf("import %s: %v", catalog[i].ID, err)
			}
		}
		scan, err := geodata.Manage(ctx, dir, "")
		if err != nil || !bytes.Equal(result, scan) {
			t.Fatalf("inventory after reopening: %v", err)
		}
		for _, entry := range catalog {
			raw, err := os.ReadFile(filepath.Join(dir, entry.SHA256+".json"))
			if err != nil {
				t.Fatal(err)
			}
			if _, err := geodata.Parse(entry.ID, raw); err != nil {
				t.Fatalf("installed %s: %v", entry.ID, err)
			}
		}
		return scan
	}

	settings := profile.ConnectionSettings{RouteMode: "rules", Rules: []profile.RouteRule{
		{Type: "geoip", Value: "ru", Action: "direct"},
		{Type: "geosite", Value: "epicgames", Action: "proxy"},
	}}
	build := func() (map[string]any, error) {
		return profile.BuildConfigWithOutbound(map[string]any{"tag": "proxy"}, false, "", settings)
	}
	before := install()
	if err := settings.LoadGeo(ctx, dir); err != nil {
		t.Fatal(err)
	}
	config, err := build()
	if err != nil {
		t.Fatal(err)
	}

	// Keep the JSON valid and the length unchanged after successful validation.
	entry, ok := geodata.Lookup("geosite:epicgames")
	if !ok || !store.Installed(ctx, entry.ID) {
		t.Fatal("missing GeoSite before corruption")
	}
	path := filepath.Join(dir, entry.SHA256+".json")
	raw, err := os.ReadFile(path)
	if err != nil {
		t.Fatal(err)
	}
	bad := bytes.Replace(raw, []byte("\n"), []byte("\t"), 1)
	if bytes.Equal(raw, bad) || !json.Valid(bad) {
		t.Fatal("expected a whitespace-only change")
	}
	if err := os.WriteFile(path, bad, 0600); err != nil {
		t.Fatal(err)
	}
	if _, err := store.Load(ctx, entry.ID); err != geodata.ErrIntegrity {
		t.Fatalf("read after corruption: %v", err)
	}
	if err := settings.LoadGeo(ctx, dir); err == nil || !strings.Contains(err.Error(), entry.ID) {
		t.Fatalf("reload after corruption: %v", err)
	}
	if cfg, err := build(); err == nil || cfg != nil {
		t.Fatal("failed reload retained previously validated rules")
	}

	if !bytes.Equal(before, install()) {
		t.Fatal("offline repair changed the inventory")
	}
	if err := settings.LoadGeo(ctx, dir); err != nil {
		t.Fatal(err)
	}
	if repaired, err := build(); err != nil || !reflect.DeepEqual(config, repaired) {
		t.Fatalf("offline repair did not restore the original configuration: %v", err)
	}
}
