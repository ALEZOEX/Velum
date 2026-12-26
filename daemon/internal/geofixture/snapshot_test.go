package main

import (
	"context"
	"errors"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"

	"velum/daemon/geodata"
)

func TestSnapshotManifest(t *testing.T) {
	dir := t.TempDir()
	_, ids, err := fixtureArgs([]string{"--games", dir})
	if err != nil {
		t.Fatal(err)
	}
	manifest, err := snapshotPlan(dir, ids)
	if err != nil {
		t.Fatal(err)
	}
	want := []string{"/geo/geoip/ru.json", "/geo/geosite/epicgames.json", "/geo/geosite/riot.json", "/geo/geosite/xbox.json", "/geo/geosite/playstation.json", "/geo/geosite/steam.json"}
	paths, _ := cachePaths(dir, ids)
	if manifest.Revision != geodata.Version || !slices.Equal(strings.Split(manifest.Files, "\n"), want) || manifest.Cache != strings.Join(paths, "\n") {
		t.Fatalf("invalid manifest: %+v", manifest)
	}
	if _, err := snapshotPlan(dir, []string{"geoip:../../unsafe"}); !errors.Is(err, geodata.ErrUnknown) {
		t.Errorf("unknown pin: %v", err)
	}
}

func TestSnapshotRejectsWrongFileBeforeStaging(t *testing.T) {
	dir := t.TempDir()
	entry, ok := geodata.Lookup("geosite:steam")
	if !ok {
		t.Fatal("missing test pin")
	}
	source := filepath.Join(dir, "geo", "geosite")
	if err := os.MkdirAll(source, 0700); err != nil {
		t.Fatal(err)
	}
	file := filepath.Join(source, "steam.json")
	cache := filepath.Join(t.TempDir(), "cache")
	store, err := geodata.New(cache)
	if err != nil {
		t.Fatal(err)
	}
	ctx := t.Context()
	for _, n := range []int{0, entry.Size - 1, entry.Size, entry.Size + 1} {
		if err := os.WriteFile(file, make([]byte, n), 0600); err != nil {
			t.Fatal(err)
		}
		if err := stageSnapshot(ctx, dir, cache, []string{entry.ID}); !errors.Is(err, geodata.ErrIntegrity) {
			t.Fatalf("%d bytes: %v", n, err)
		}
		if store.Installed(ctx, entry.ID) {
			t.Fatal("published untrusted file")
		}
	}
	if err := stageSnapshot(ctx, dir, cache, []string{"geoip:unknown"}); !errors.Is(err, geodata.ErrUnknown) {
		t.Fatalf("unknown pin: %v", err)
	}
	cancelled, cancel := context.WithCancel(ctx)
	cancel()
	if err := stageSnapshot(cancelled, dir, cache, []string{entry.ID}); !errors.Is(err, context.Canceled) {
		t.Fatalf("cancellation: %v", err)
	}
	if err := os.Remove(file); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink(filepath.Join(t.TempDir(), "file.json"), file); err == nil {
		if err := stageSnapshot(ctx, dir, cache, []string{entry.ID}); !errors.Is(err, geodata.ErrCache) {
			t.Fatalf("symlink: %v", err)
		}
	}
}
