package geodata_test

import (
	"os"
	"path/filepath"
	"reflect"
	"strings"
	"testing"

	"velum/daemon/geodata"
	"velum/daemon/profile"
)

// Desktop and Android prepare their inline rule sets through LoadGeo. Only
// approved IDs may cross that boundary in a diagnostic.
func TestCatalogLoadDiagnostics(t *testing.T) {
	dir := filepath.Join(t.TempDir(), "private-cache")
	store, err := geodata.New(dir)
	if err != nil {
		t.Fatal(err)
	}
	for _, entry := range geodata.Catalog() {
		t.Run(entry.ID, func(t *testing.T) {
			kind, name, _ := strings.Cut(entry.ID, ":")
			settings := profile.ConnectionSettings{RouteMode: "rules", Rules: []profile.RouteRule{
				{Type: kind, Value: name, Action: "direct"},
			}}
			check := func(want error) {
				t.Helper()
				set, err := store.Load(t.Context(), entry.ID)
				if err != want || !reflect.DeepEqual(set, geodata.Set{}) {
					t.Fatalf("want empty set and %v, got error %v, empty=%t", want, err, reflect.DeepEqual(set, geodata.Set{}))
				}
				err = settings.LoadGeo(t.Context(), dir)
				if err == nil || !strings.Contains(err.Error(), entry.ID) ||
					strings.Contains(err.Error(), "private-cache") || strings.Contains(err.Error(), entry.SHA256) {
					t.Fatalf("expected a path-free diagnostic for %s, got %v", entry.ID, err)
				}
			}
			check(geodata.ErrNotInstalled)
			// Preserve the expected size to exercise digest verification.
			path := filepath.Join(dir, entry.SHA256+".json")
			if err := os.WriteFile(path, make([]byte, entry.Size), 0600); err != nil {
				t.Fatal(err)
			}
			check(geodata.ErrIntegrity)
		})
	}
	t.Run("unknown", func(t *testing.T) {
		settings := profile.ConnectionSettings{RouteMode: "rules", Rules: []profile.RouteRule{
			{Type: "geosite", Value: "../private-input", Action: "direct"},
		}}
		err := settings.LoadGeo(t.Context(), dir)
		if err == nil || strings.Contains(err.Error(), "private-input") || strings.Contains(err.Error(), "private-cache") {
			t.Fatalf("expected a generic error for an untrusted ID, got %v", err)
		}
	})
}
