package main

import (
	"os"
	"path/filepath"
	"testing"

	"github.com/sagernet/sing-box/experimental/libbox"
)

// A successful config check misses the cache open during BoxService.Start.
// Use the real platform writer and no inbounds, TUN or public servers.
func TestLibboxPrivateCache(t *testing.T) {
	for _, dir := range []string{"", ".", "/", "relative", "/tmp/../"} {
		if setupPlatform(dir) == nil {
			t.Fatalf("accepted non-private path %q", dir)
		}
	}
	dir := t.TempDir()
	if err := setupPlatform(dir); err != nil {
		t.Fatal(err)
	}
	box, err := libbox.NewService(`{"log":{"disabled":true},"outbounds":[{"type":"direct"}]}`, &androidPlatform{fd: -1, name: "test0", index: 55, mtu: 1500})
	if err != nil {
		t.Fatal(err)
	}
	if err = box.Start(); err != nil {
		_ = box.Close()
		t.Fatal(err)
	}
	if err := box.Close(); err != nil {
		t.Fatal(err)
	}
	if st, err := os.Stat(filepath.Join(dir, "libbox", "cache.db")); err != nil || !st.Mode().IsRegular() {
		t.Fatalf("libbox did not create its private cache: %v", err)
	}
}
