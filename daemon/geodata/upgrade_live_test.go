//go:build geo_live

package geodata

import (
	"context"
	"encoding/json"
	"errors"
	"path/filepath"
	"slices"
	"testing"
	"time"
)

// Historical pins are intentionally TEST ONLY. Adding them to previousCatalog
// would widen the set of old, usable direct exceptions on customer machines.
func TestPinnedGeoUpgrade(t *testing.T) {
	const from = "c23902cd520da6af2ae0a4edb8e9ae19e1058a21"
	for _, old := range []source{
		{Entry{"geosite:google", from, "b5b743b4783fa28462ee6731509952b53f3fa3babb0358ff17f7fe69ac94787f", 28965, 1081}, "google.com", googleRegex},
		{Entry{"geoip:cn", from, "132ca880681a0a4cda100ddacc8e5f66977168de3148f156951d369be925de5b", 146879, 5424}, "1.1.8.0/24", nil},
	} {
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
					result.Entries[0] != installedItem(target.Entry, want.Entry) || result.Entries[0].UpdateAvailable != (want.Version == from) {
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
			if old.ID == "geoip:cn" {
				for _, cidr := range []string{"103.220.156.0/23", "240a:a027:2::/47"} {
					if slices.Contains(before.IPCIDR, cidr) || !slices.Contains(after.IPCIDR, cidr) {
						t.Fatal("missing CIDR delta", cidr)
					}
				}
			} else if slices.Contains(before.Domain, "aicode.clients.google.com") || !slices.Contains(after.Domain, "aicode.clients.google.com") {
				t.Fatal("missing domain delta")
			}
		})
	}
}
