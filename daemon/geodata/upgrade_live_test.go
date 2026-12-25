//go:build geo_live

package geodata

import (
	"context"
	"encoding/json"
	"errors"
	"path/filepath"
	"testing"
	"time"
)

func TestPinnedGeoUpgrade(t *testing.T) {
	for _, old := range upgradePredecessors() {
		t.Run(old.ID, func(t *testing.T) {
			ctx, cancel := context.WithTimeout(t.Context(), time.Minute)
			defer cancel()
			target, ok := lookup(old.ID)
			if !ok || target.Version == old.Version {
				t.Fatal("missing upgrade target")
			}
			s, err := New(filepath.Join(t.TempDir(), "cache"))
			if err != nil {
				t.Fatal(err)
			}
			if err = s.update(ctx, old); err != nil {
				t.Fatal("fetch predecessor", err)
			}
			before, err := s.load(ctx, old)
			if err != nil {
				t.Fatal(err)
			}
			verify := func(install bool, want source) {
				t.Helper()
				id := ""
				if install {
					id = target.ID
				}
				raw, err := s.manage(ctx, id, []source{target}, history{old.ID: {old}})
				if err != nil {
					t.Fatal(err)
				}
				var result struct{ Entries []inventoryItem }
				if json.Unmarshal(raw, &result) != nil || len(result.Entries) != 1 ||
					result.Entries[0] != installedItem(target.Entry, want.Entry) || result.Entries[0].UpdateAvailable != (want.Version == old.Version) {
					t.Fatal("incorrect installed revision or update status")
				}
			}
			verify(false, old)
			bad := target
			bad.SHA256 = old.SHA256[:32] + target.SHA256[32:]
			if err = s.update(ctx, bad); !errors.Is(err, ErrIntegrity) {
				t.Fatal("invalid pin accepted or wrong failure", err)
			}
			verify(false, old)
			verify(true, target)
			verify(false, target)
			after, err := s.Load(ctx, target.ID)
			if err != nil {
				t.Fatal(err)
			}
			if _, err = s.load(ctx, old); err != nil {
				t.Fatal("old client lost its approved file", err)
			}
			checkUpgradeDelta(t, old.ID, before, after)
		})
	}
}
