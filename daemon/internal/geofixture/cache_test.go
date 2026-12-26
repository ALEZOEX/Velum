package main

import (
	"os"
	"path/filepath"
	"testing"

	"velum/daemon/geodata"
)

func TestGameCachePaths(t *testing.T) {
	dir := t.TempDir()
	if err := os.WriteFile(filepath.Join(dir, "unrelated.json"), nil, 0600); err != nil {
		t.Fatal(err)
	}
	_, ids, err := fixtureArgs([]string{"--games", dir})
	if err != nil {
		t.Fatal(err)
	}
	paths, err := cachePaths(dir, ids)
	if err != nil || len(paths) != 5 {
		t.Fatalf("paths %q, error %v", paths, err)
	}
	seen := make(map[string]bool)
	for i, path := range paths {
		entry, ok := geodata.Lookup(ids[i])
		if !ok || path != filepath.Join(dir, entry.SHA256+".json") || seen[path] {
			t.Fatalf("unexpected or duplicate path %q for %s", path, ids[i])
		}
		seen[path] = true
	}
	if paths, err := cachePaths(dir, append(ids, "unknown")); err != geodata.ErrUnknown || paths != nil {
		t.Fatalf("unexpected partial list %q, error %v", paths, err)
	}
}
