//go:build geo_live || geo_archive

package geodata

import (
	"slices"
	"testing"
)

// Historical pins are intentionally TEST ONLY. Adding them to previousCatalog
// would widen the set of old, usable direct exceptions on customer machines.
func upgradePredecessors() []source {
	const from = "c23902cd520da6af2ae0a4edb8e9ae19e1058a21"
	return []source{
		{Entry{"geosite:google", from, "b5b743b4783fa28462ee6731509952b53f3fa3babb0358ff17f7fe69ac94787f", 28965, 1081}, "google.com", googleRegex},
		{Entry{"geoip:cn", from, "132ca880681a0a4cda100ddacc8e5f66977168de3148f156951d369be925de5b", 146879, 5424}, "1.1.8.0/24", nil},
	}
}

func checkUpgradeDelta(t *testing.T, id string, before, after Set) {
	t.Helper()
	if id == "geoip:cn" {
		for _, cidr := range []string{"103.220.156.0/23", "240a:a027:2::/47"} {
			if slices.Contains(before.IPCIDR, cidr) || !slices.Contains(after.IPCIDR, cidr) {
				t.Fatal("missing CIDR delta", cidr)
			}
		}
	} else if slices.Contains(before.Domain, "aicode.clients.google.com") || !slices.Contains(after.Domain, "aicode.clients.google.com") {
		t.Fatal("missing domain delta")
	}
}
