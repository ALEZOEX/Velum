package main

import (
	"context"
	"io"
	"os"
	"path/filepath"
	"strings"

	"velum/daemon/geodata"
)

// CI checks out only these pinned files on a cold cache. Never trust a
// checkout (or an Actions cache) merely because the Git revision matched.
type snapshotManifest struct {
	Revision string `json:"revision"`
	Files    string `json:"files"`
	Cache    string `json:"cache"`
}

func snapshotPath(id string) string {
	return "geo/" + strings.Replace(id, ":", "/", 1) + ".json"
}

func snapshotPlan(dir string, ids []string) (snapshotManifest, error) {
	paths, err := cachePaths(dir, ids) // rejects anything outside the catalog
	if err != nil {
		return snapshotManifest{}, err
	}
	sources := make([]string, 0, len(ids))
	for _, id := range ids {
		sources = append(sources, "/"+snapshotPath(id))
	}
	return snapshotManifest{geodata.Version, strings.Join(sources, "\n"), strings.Join(paths, "\n")}, nil
}

func stageSnapshot(ctx context.Context, dir, cache string, ids []string) error {
	if !filepath.IsAbs(dir) {
		return geodata.ErrCache
	}
	root, err := os.OpenRoot(dir)
	if err != nil {
		return err
	}
	defer root.Close()
	for _, id := range ids {
		if err := ctx.Err(); err != nil {
			return err
		}
		entry, ok := geodata.Lookup(id)
		if !ok {
			return geodata.ErrUnknown
		}
		raw, err := readSource(root, entry)
		if err != nil {
			return err
		}
		// Same size, digest, semantic validation and atomic publication
		// as a user-selected file. No network fallback for damaged input.
		if _, err := geodata.Import(ctx, cache, id, raw); err != nil {
			return err
		}
	}
	return nil
}

func readSource(root *os.Root, entry geodata.Entry) ([]byte, error) {
	path := filepath.FromSlash(snapshotPath(entry.ID))
	before, err := root.Lstat(path)
	if err != nil || !before.Mode().IsRegular() {
		return nil, geodata.ErrCache
	}
	if before.Size() != int64(entry.Size) {
		return nil, geodata.ErrIntegrity
	}
	f, err := root.Open(path)
	if err != nil {
		return nil, err
	}
	defer f.Close()
	if st, err := f.Stat(); err != nil || !os.SameFile(st, before) {
		return nil, geodata.ErrCache
	}
	return io.ReadAll(io.LimitReader(f, int64(entry.Size)+1))
}
