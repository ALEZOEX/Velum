//go:build geo_review

package geodata

import (
	"io"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

// The maintainer supplies independently verified snapshots. This check is
// offline and never creates, updates or implicitly approves a catalog pin.
func TestReviewedSnapshots(t *testing.T) {
	dir := os.Getenv("VELUM_GEO_SNAPSHOTS")
	if !filepath.IsAbs(dir) {
		t.Fatal("set VELUM_GEO_SNAPSHOTS to an absolute directory containing <commit>/geo/...")
	}
	root, err := os.OpenRoot(dir)
	if err != nil {
		t.Fatal(err)
	}
	defer root.Close()
	for _, target := range catalog {
		for _, pin := range append([]source{target}, previousCatalog[target.ID]...) {
			t.Run(pin.sourcePath(), func(t *testing.T) {
				if err := verifySnapshot(root, pin); err != nil {
					t.Fatal(err)
				}
			})
		}
	}
}

func verifySnapshot(root *os.Root, pin source) error {
	data, err := readSnapshot(root, pin)
	if err != nil {
		return err
	}
	_, err = pin.parse(data)
	return err
}

// A candidate has no known size yet. Bound the read in both cases.
func readSnapshot(root *os.Root, pin source) ([]byte, error) {
	path := filepath.FromSlash(pin.sourcePath())
	info, err := root.Lstat(path)
	if err != nil {
		return nil, err
	}
	if !info.Mode().IsRegular() || info.Size() <= 0 || info.Size() > MaxSize || (pin.Size != 0 && info.Size() != int64(pin.Size)) {
		return nil, ErrIntegrity
	}
	file, err := root.Open(path)
	if err != nil {
		return nil, err
	}
	defer file.Close()
	data, err := io.ReadAll(io.LimitReader(file, MaxSize+1))
	if err != nil {
		return nil, err
	}
	if int64(len(data)) != info.Size() {
		return nil, ErrIntegrity
	}
	return data, nil
}

func TestSnapshotVerifier(t *testing.T) {
	t.Run("diff", checkSnapshotDiff)
	dir := t.TempDir()
	root, err := os.OpenRoot(dir)
	if err != nil {
		t.Fatal(err)
	}
	defer root.Close()
	src := sampleSource()
	if err := verifySnapshot(root, src); !os.IsNotExist(err) {
		t.Fatalf("missing source: %v", err)
	}
	path := filepath.Join(dir, src.Version, "geo", "geosite", "test.json")
	if err := os.MkdirAll(filepath.Dir(path), 0700); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(path, []byte(sample), 0600); err != nil {
		t.Fatal(err)
	}
	if err := verifySnapshot(root, src); err != nil {
		t.Fatal(err)
	}
	src.Count++
	if err := verifySnapshot(root, src); err != ErrInvalid {
		t.Fatalf("count mismatch: %v", err)
	}
	src.Count--
	src.SHA256 = strings.Repeat("0", 64)
	if err := verifySnapshot(root, src); err != ErrIntegrity {
		t.Fatalf("digest mismatch: %v", err)
	}
}
