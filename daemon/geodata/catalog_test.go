package geodata

import (
	"encoding/json"
	"regexp"
	"strings"
	"testing"
)

func TestCatalog(t *testing.T) {
	entries := Catalog()
	if len(entries) == 0 {
		t.Fatal("empty catalog")
	}
	entries[0].ID = "replaced"
	if Catalog()[0].ID == "replaced" {
		t.Fatal("catalog shared with caller")
	}
	ids := map[string]bool{}
	url := regexp.MustCompile(`^https://raw\.githubusercontent\.com/MetaCubeX/meta-rules-dat/[0-9a-f]{40}/geo/(geoip|geosite)/[a-z0-9-]+\.json$`)
	size := 0
	for _, s := range catalog {
		size += s.Size
		if ids[s.ID] {
			t.Fatalf("duplicate %q", s.ID)
		}
		ids[s.ID] = true
		t.Run(s.ID, func(t *testing.T) {
			entry, ok := Lookup(s.ID)
			if !ok || entry != s.Entry || entry.Version != Version {
				t.Fatal("invalid catalog entry")
			}
			versions, digests := map[string]bool{}, map[string]bool{}
			for _, pin := range append([]source{s}, previousCatalog[s.ID]...) {
				if pin.ID != s.ID || !pin.validPin() || !url.MatchString(pin.url()) {
					t.Fatalf("invalid pin for %s at %s", s.ID, pin.Version)
				}
				if versions[pin.Version] || digests[pin.SHA256] {
					t.Fatalf("duplicate revision or digest at %s", pin.Version)
				}
				versions[pin.Version], digests[pin.SHA256] = true, true
				for _, expr := range pin.regex {
					if _, err := regexp.Compile(expr); err != nil {
						t.Fatalf("invalid expression at %s: %v", pin.Version, err)
					}
				}
			}
			b, err := json.Marshal(entry)
			if err != nil || strings.Contains(string(b), "https:") {
				t.Fatal("unsafe catalog metadata")
			}
		})
	}
	for id, pins := range previousCatalog {
		if !ids[id] || len(pins) == 0 {
			t.Fatalf("orphaned or empty history for %s", id)
		}
	}
	if size > 5<<20 {
		t.Fatalf("catalog exceeds 5 MiB: %d bytes", size)
	}
}
