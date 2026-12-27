//go:build geo_review

package geodata

import (
	"bytes"
	"os"
	"path/filepath"
	"testing"
)

func TestImportReviewedFiles(t *testing.T) {
	root, err := os.OpenRoot(os.Getenv("VELUM_GEO_SNAPSHOTS"))
	if err != nil {
		t.Fatal(err)
	}
	defer root.Close()
	dir := filepath.Join(t.TempDir(), "cache")
	for _, id := range []string{"geoip:ru", "geosite:epicgames", "geosite:category-ads", "geosite:win-spy"} {
		src, ok := lookup(id)
		if !ok {
			t.Fatal(id)
		}
		raw, err := readSnapshot(root, src)
		if err != nil {
			t.Fatal(err)
		}
		results := make(chan error, 3)
		for range cap(results) {
			go func() {
				got, err := Import(t.Context(), dir, id, raw)
				if err == nil {
					want, scanErr := Manage(t.Context(), dir, "")
					if scanErr != nil || !bytes.Equal(got, want) {
						t.Errorf("%s inventory mismatch: %v", id, scanErr)
					}
				}
				results <- err
			}()
		}
		for range cap(results) {
			if err := <-results; err != nil {
				t.Error(id, err)
			}
		}
		bad := bytes.Clone(raw)
		bad[len(bad)/2] ^= 1
		if data, err := Import(t.Context(), dir, id, bad); err != ErrIntegrity || data != nil {
			t.Fatalf("%s corrupt input accepted on cache hit: %v", id, err)
		}
		got, err := readPrivate(filepath.Join(dir, src.SHA256+".json"), src.Size)
		if err != nil || !bytes.Equal(got, raw) {
			t.Fatalf("%s incorrect cache file: %v", id, err)
		}
	}
}
