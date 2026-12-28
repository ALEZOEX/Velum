package geodata

import (
	"os"
	"testing"
)

func TestStoreRejectsDirectoryReplacedBeforeFirstRead(t *testing.T) {
	original := storeFor(t)
	if err := os.Rename(original.dir, original.dir+".old"); err != nil {
		t.Fatal(err)
	}
	replacement, err := New(original.dir)
	if err != nil {
		t.Fatal(err)
	}
	const id = "geosite:telegram"
	if _, err := original.Load(t.Context(), id); err != ErrCache {
		t.Fatalf("original store accepted replacement directory: %v", err)
	}
	if _, err := replacement.Load(t.Context(), id); err != ErrNotInstalled {
		t.Fatalf("new store could not use empty directory: %v", err)
	}
}
