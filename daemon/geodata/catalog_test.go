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
	digest := regexp.MustCompile("^[0-9a-f]{64}$")
	size := 0
	for _, s := range catalog {
		size += s.Size
		if ids[s.ID] {
			t.Fatalf("duplicate %q", s.ID)
		}
		ids[s.ID] = true
		t.Run(s.ID, func(t *testing.T) {
			entry, ok := Lookup(s.ID)
			if !ok || entry != s.Entry || entry.Version != Version || !digest.MatchString(s.SHA256) || !url.MatchString(s.url()) {
				t.Fatal("invalid source or digest")
			}
			if s.Size < 1 || s.Size > MaxSize || s.Count < 1 || s.Count > MaxRules || s.probe == "" {
				t.Fatal("invalid limits or probe")
			}
			b, err := json.Marshal(entry)
			if err != nil || strings.Contains(string(b), "https:") {
				t.Fatal("unsafe catalog metadata")
			}
		})
	}
	if size > 5<<20 {
		t.Fatalf("catalog exceeds 5 MiB: %d bytes", size)
	}
}
