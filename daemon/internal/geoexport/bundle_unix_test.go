//go:build unix

package main

import (
	"bytes"
	"encoding/json"
	"errors"
	"os"
	"path/filepath"
	"slices"
	"testing"

	"velum/daemon/geodata"
)

func TestPublishBundle(t *testing.T) {
	path, out := privateDir(t)
	files := []exportFile{
		{"z.json", []byte(" {\r\n\t\"text\": \"тест & < >\"}\r\n")},
		{"a.json", []byte(`{"escaped":"\\u0041"}`)},
	}
	if err := publishBundle(out, files); err != nil {
		t.Fatal(err)
	}
	names, err := os.ReadDir(path)
	if err != nil || len(names) != 3 {
		t.Fatal("unexpected output", names, err)
	}
	for _, name := range names {
		info, err := name.Info()
		if err != nil || info.Mode() != 0600 {
			t.Fatal("unexpected file permissions", info, err)
		}
	}
	raw, err := os.ReadFile(filepath.Join(path, "velum-geo-bundle.json"))
	if err != nil {
		t.Fatal(err)
	}
	var items []string
	if err := json.Unmarshal(raw, &items); err != nil || !slices.Equal(items, []string{
		"velum-geo-v1", string(files[0].data), string(files[1].data),
	}) {
		t.Fatal("wrong bundle contents", items, err)
	}
	for _, file := range files {
		got, err := os.ReadFile(filepath.Join(path, file.name))
		if err != nil || !bytes.Equal(got, file.data) {
			t.Fatal("individual file changed", file.name, err)
		}
	}
}

func TestBundleRollback(t *testing.T) {
	files := []exportFile{{"a.json", []byte("{}")}, {"b.json", []byte("[]")}}
	for _, conflict := range []string{"b.json", "velum-geo-bundle.json"} {
		t.Run(conflict, func(t *testing.T) {
			path, out := privateDir(t)
			target := filepath.Join(path, conflict)
			if err := os.Symlink("missing", target); err != nil {
				t.Fatal(err)
			}
			if err := publishBundle(out, files); !errors.Is(err, os.ErrExist) {
				t.Fatal(err)
			}
			names, err := os.ReadDir(path)
			if err != nil || len(names) != 1 {
				t.Fatal("partial output", names, err)
			}
			if dest, err := os.Readlink(target); err != nil || dest != "missing" {
				t.Fatal("existing link changed", err)
			}
		})
	}
}

func TestBundleLimits(t *testing.T) {
	files := make([]exportFile, 65)
	for i := range files {
		files[i].data = []byte("{}")
	}
	if _, err := encodeBundle(files[:64]); err != nil {
		t.Fatal(err)
	}
	if _, err := encodeBundle(files); err == nil {
		t.Fatal("accepted 65 items")
	}
	files = files[:1]
	files[0].data = []byte{0xff}
	if _, err := encodeBundle(files); err == nil {
		t.Fatal("accepted invalid UTF-8")
	}
	// A tab expands to two bytes in the encoded string.
	padding := 2097152 - len(`["velum-geo-v1","{}\t"]`)
	files[0].data = append([]byte("{}\t"), bytes.Repeat([]byte(" "), padding)...)
	if data, err := encodeBundle(files); err != nil || len(data) != 2097152 {
		t.Fatal(len(data), err)
	}
	files[0].data = append(files[0].data, ' ')
	if _, err := encodeBundle(files); err == nil {
		t.Fatal("accepted oversized encoded bundle")
	}
}

func TestBundleRequiresVerifiedSources(t *testing.T) {
	if os.Geteuid() == 0 {
		t.Skip("geoexport requires unprivileged user")
	}
	path, cache := privateDir(t)
	out, _ := privateDir(t)
	entry, _ := geodata.Lookup("geoip:telegram")
	if err := write(cache, entry.SHA256+".json", bytes.Repeat([]byte(" "), entry.Size)); err != nil {
		t.Fatal(err)
	}
	if err := run([]string{"--bundle", path, out, entry.ID}); !errors.Is(err, geodata.ErrIntegrity) {
		t.Fatal(err)
	}
	if names, err := os.ReadDir(out); err != nil || len(names) != 0 {
		t.Fatal("partial output", names, err)
	}
}

func TestFullCatalogArguments(t *testing.T) {
	entries := geodata.Catalog()
	args, bundle, err := exportArgs([]string{"--bundle", "--all", "/cache", "/out"})
	if err != nil || !bundle || len(args) != len(entries)+2 || args[0] != "/cache" || args[1] != "/out" {
		t.Fatal(args, bundle, err)
	}
	for i, entry := range entries {
		if args[i+2] != entry.ID {
			t.Fatalf("item %d: got %s, want %s", i, args[i+2], entry.ID)
		}
	}
	for _, invalid := range [][]string{
		{"--all", "/cache", "/out"},
		{"--all", "--bundle", "/cache", "/out"},
		{"--bundle", "--all", "/cache"},
		{"--bundle", "--all", "/cache", "/out", entries[0].ID},
		{"--bundle", "--all", "--all", "/cache", "/out"},
		{"--bundle", "/cache", "/out", "--all"},
		{"--bundle", "/cache", "/out", entries[0].ID, "--all"},
		{"--bundle", "--all", "relative", "/out"},
		{"--bundle", "--all", "/cache", "--unknown"},
	} {
		if _, _, err := exportArgs(invalid); err == nil {
			t.Fatalf("accepted %q", invalid)
		}
	}
}
