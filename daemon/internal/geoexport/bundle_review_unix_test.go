//go:build unix && geo_review

package main

import (
	"bytes"
	"encoding/json"
	"errors"
	"io/fs"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"velum/daemon/geodata"
)

// Use the same offline snapshots as geodata.TestReviewedSnapshots. Export in
// catalog order so the result can be checked by test-android-signed-geo.py.
func TestReviewedCatalogBundle(t *testing.T) {
	dir := os.Getenv("VELUM_GEO_SNAPSHOTS")
	if !filepath.IsAbs(dir) {
		t.Fatal("set VELUM_GEO_SNAPSHOTS to an absolute directory containing <commit>/geo/...")
	}
	root, err := os.OpenRoot(dir)
	if err != nil {
		t.Fatal(err)
	}
	defer root.Close()

	path, cache := privateDir(t)
	entries := geodata.Catalog()
	var ids []string
	for _, entry := range entries {
		name := filepath.Join(entry.Version, "geo", strings.Replace(entry.ID, ":", "/", 1)+".json")
		info, err := root.Lstat(name)
		if err != nil || !info.Mode().IsRegular() || info.Size() != int64(entry.Size) {
			t.Fatalf("invalid snapshot for %s: %v", entry.ID, err)
		}
		data, err := fs.ReadFile(root.FS(), name)
		if err != nil {
			t.Fatal(err)
		}
		if err := write(cache, entry.SHA256+".json", data); err != nil {
			t.Fatal(err)
		}
		ids = append(ids, entry.ID)
	}

	export := func(explicit bool) []byte {
		t.Helper()
		out, _ := privateDir(t)
		args := []string{"--bundle", "--all", path, out}
		if explicit {
			args = append([]string{"--bundle", path, out}, ids...)
		}
		if err := run(args); err != nil {
			t.Fatal(err)
		}
		data, err := os.ReadFile(filepath.Join(out, bundleName))
		if err != nil {
			t.Fatal(err)
		}
		return data
	}
	raw := export(false)
	if len(raw) > 2<<20 || !bytes.Equal(raw, export(true)) {
		t.Fatal("full bundle exceeds the app limit or is not reproducible")
	}
	var items []string
	if err := json.Unmarshal(raw, &items); err != nil || len(items) != len(ids)+1 || items[0] != "velum-geo-v1" {
		t.Fatal("invalid full catalog bundle", err)
	}
	for i, id := range ids {
		if _, err := geodata.Parse(id, []byte(items[i+1])); err != nil {
			t.Fatalf("bundle item %d (%s): %v", i, id, err)
		}
	}

	// A late failure must not publish the preceding valid files.
	last := entries[len(entries)-1]
	if err := os.WriteFile(filepath.Join(path, last.SHA256+".json"), make([]byte, last.Size), 0600); err != nil {
		t.Fatal(err)
	}
	out, _ := privateDir(t)
	if err := run([]string{"--bundle", "--all", path, out}); !errors.Is(err, geodata.ErrIntegrity) {
		t.Fatalf("corrupted final entry: %v", err)
	}
	if names, err := os.ReadDir(out); err != nil || len(names) != 0 {
		t.Fatal("partial output", names, err)
	}
}
