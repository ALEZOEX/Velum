package geodata

import (
	"os"
	"path/filepath"
	"strings"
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

func TestCacheOpenPath(t *testing.T) {
	tail := strings.Repeat(`dir\`, 70) + "cache.json"
	for name, want := range map[string]string{
		`C:\cache.json`:                `C:\cache.json`,
		`C:\` + tail:                   `\\?\C:\` + tail,
		`\\server\share\` + tail:       `\\?\UNC\server\share\` + tail,
		`\\?\C:\` + tail:               `\\?\C:\` + tail,
		`\\?\UNC\server\share\` + tail: `\\?\UNC\server\share\` + tail,
	} {
		if got := cacheOpenPath(name); got != want {
			t.Errorf("cacheOpenPath(%q) = %q, want %q", name, got, want)
		}
	}
}

func TestReadPrivateLongPath(t *testing.T) {
	dir := filepath.Join(t.TempDir(), strings.Repeat("a", 130), strings.Repeat("b", 130))
	if err := os.MkdirAll(dir, 0700); err != nil {
		t.Fatal(err)
	}
	name := filepath.Join(dir, "cache.json")
	const body = "fixture"
	if err := os.WriteFile(name, []byte(body), 0600); err != nil {
		t.Fatal(err)
	}
	if data, err := readPrivate(name, len(body)); err != nil || string(data) != body {
		t.Fatalf("readPrivate = %q, %v", data, err)
	}
}

func TestReadPrivateRejectsHardLinkAndReleasesHandle(t *testing.T) {
	dir := t.TempDir()
	target, link := filepath.Join(dir, "target"), filepath.Join(dir, "cache.json")
	if err := os.WriteFile(target, []byte("fixture"), 0600); err != nil {
		t.Fatal(err)
	}
	if err := os.Link(target, link); err != nil {
		t.Skipf("hard links unavailable: %v", err)
	}
	if _, err := readPrivate(link, len("fixture")); err != ErrCache {
		t.Fatalf("read hard link: %v", err)
	}
	// The cache handle does not share delete access.
	if err := os.Remove(link); err != nil {
		t.Fatal(err)
	}
}
