package geodata

import (
	"os"
	"path/filepath"
	"testing"
)

func TestOpenCacheFileRejectsSubstitutedSymlink(t *testing.T) {
	dir := t.TempDir()
	target := filepath.Join(dir, "target")
	if err := os.WriteFile(target, []byte("fixture"), 0600); err != nil {
		t.Fatal(err)
	}
	link := filepath.Join(dir, "cache.json")
	if err := os.Symlink(target, link); err != nil {
		t.Skipf("symlink unavailable: %v", err)
	}
	file, err := openCacheFile(link)
	if err == nil {
		file.Close()
		t.Fatal("opened symlink target")
	}
}
