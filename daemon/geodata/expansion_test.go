//go:build geo_review

package geodata

import (
	"encoding/json"
	"os"
	"path/filepath"
	"slices"
	"testing"
)

// Exercise additions together with existing datasets in one offline cache.
// A new entry must not inherit another entry's installed state or replace it.
func TestCatalogExpansion(t *testing.T) {
	dir := os.Getenv("VELUM_GEO_SNAPSHOTS")
	if !filepath.IsAbs(dir) {
		t.Fatal("set VELUM_GEO_SNAPSHOTS to an absolute directory containing <commit>/geo/...")
	}
	root, err := os.OpenRoot(dir)
	if err != nil {
		t.Fatal(err)
	}
	defer root.Close()

	ctx := t.Context()
	store := storeFor(t)
	want := make([]inventoryItem, 0, len(catalog))
	for _, pin := range catalog {
		t.Run(pin.ID, func(t *testing.T) {
			body, err := readSnapshot(root, pin)
			if err != nil {
				t.Fatal(err)
			}
			// A parseable whitespace change must fail even at the right size.
			corrupt := slices.Clone(body)
			i := slices.Index(corrupt, '\n')
			if i < 0 {
				t.Fatal("no whitespace to replace")
			}
			corrupt[i] = '\t'
			store.client.Transport = candidateResponse(t, pin, string(corrupt))
			if err := store.Update(ctx, pin.ID); err != ErrIntegrity {
				t.Fatalf("changed source: %v", err)
			}
			if _, err := store.Load(ctx, pin.ID); err != ErrNotInstalled {
				t.Fatalf("unexpected cache state after rejection: %v", err)
			}
			store.client.Transport = candidateResponse(t, pin, string(body))
			if err := store.Update(ctx, pin.ID); err != nil {
				t.Fatal(err)
			}
		})
		want = append(want, installedItem(pin.Entry, pin.Entry))
	}

	data, err := Manage(ctx, store.dir, "")
	if err != nil {
		t.Fatal(err)
	}
	var inventory struct {
		Entries []inventoryItem `json:"entries"`
	}
	if err := json.Unmarshal(data, &inventory); err != nil {
		t.Fatal(err)
	}
	if len(inventory.Entries) != len(want) {
		t.Fatalf("got %d entries, want %d", len(inventory.Entries), len(want))
	}
	for i, got := range inventory.Entries {
		if got != want[i] {
			t.Errorf("%s after reopening: %+v", want[i].ID, got)
		}
	}
}
