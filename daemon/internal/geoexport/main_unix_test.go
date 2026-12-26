//go:build unix

package main

import (
	"bytes"
	"errors"
	"os"
	"path/filepath"
	"testing"

	"velum/daemon/geodata"
)

func privateDir(t *testing.T) (string, *os.File) {
	t.Helper()
	path, err := filepath.EvalSymlinks(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	if err := os.Chmod(path, 0700); err != nil {
		t.Fatal(err)
	}
	d, err := directory(path)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { d.Close() })
	return path, d
}

func TestExclusiveExport(t *testing.T) {
	path, d := privateDir(t)
	entry, _ := geodata.Lookup("geoip:ru")
	name := entry.SHA256 + ".json"
	data := bytes.Repeat([]byte{'x'}, entry.Size)
	if err := write(d, name, data); err != nil {
		t.Fatal(err)
	}
	if err := write(d, name, nil); !errors.Is(err, os.ErrExist) {
		t.Fatal(err)
	}
	got, err := read(d, entry)
	if err != nil || !bytes.Equal(got, data) {
		t.Fatal("original changed or inaccessible", err)
	}
	out, _ := privateDir(t)
	if os.Geteuid() != 0 {
		if err := run([]string{path, out, entry.ID}); !errors.Is(err, geodata.ErrIntegrity) {
			t.Fatal(err)
		}
		files, err := os.ReadDir(out)
		if err != nil || len(files) != 0 {
			t.Fatal("corrupt export", err)
		}
	}
	file := filepath.Join(path, name)
	if err := os.Chmod(file, 0644); err != nil {
		t.Fatal(err)
	}
	if _, err := read(d, entry); err == nil {
		t.Fatal("accepted public file")
	}
	if err := os.Chmod(file, 0600); err != nil {
		t.Fatal(err)
	}
	if err := os.Link(file, file+".link"); err != nil {
		t.Fatal(err)
	}
	if _, err := read(d, entry); err == nil {
		t.Fatal("accepted hard link")
	}
}

func TestUnsafePaths(t *testing.T) {
	path, d := privateDir(t)
	entry, _ := geodata.Lookup("geoip:ru")
	if err := os.Symlink(path, filepath.Join(path, "alias")); err != nil {
		t.Fatal(err)
	}
	if _, err := directory(filepath.Join(path, "alias")); err == nil {
		t.Fatal("accepted directory link")
	}
	name := entry.SHA256 + ".json"
	if err := os.Symlink("missing", filepath.Join(path, name)); err != nil {
		t.Fatal(err)
	}
	if _, err := read(d, entry); err == nil {
		t.Fatal("accepted source link")
	}
	if err := write(d, name, nil); !errors.Is(err, os.ErrExist) {
		t.Fatal(err)
	}
	for _, id := range []string{"../geoip:ru", "geoip:ru/../ru", "/tmp/file", ""} {
		if err := run([]string{path, filepath.Dir(path), id}); err == nil {
			t.Fatal("accepted invalid ID")
		}
	}
	if err := os.Chmod(path, 0755); err != nil {
		t.Fatal(err)
	}
	if _, err := directory(path); err == nil {
		t.Fatal("accepted public directory")
	}
}
