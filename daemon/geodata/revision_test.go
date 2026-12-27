package geodata

import (
	"encoding/json"
	"path/filepath"
	"slices"
	"strings"
	"testing"
)

func TestExplicitRevision(t *testing.T) {
	if len(reviewedCatalog) != len(catalog) {
		t.Fatal("incomplete reviewed catalog")
	}
	for i, pin := range reviewedCatalog {
		base := catalog[i]
		if pin.ID != base.ID || !pin.validPin() || pin.Version != ReviewedVersion || pin.probe != base.probe {
			t.Fatalf("bad pin for %s", base.ID)
		}
		want := base.regex
		switch pin.ID {
		case "geosite:epicgames":
			want = []string{base.regex[1], base.regex[2], base.regex[0]}
		case "geosite:google", "geosite:google-play":
			want = []string{base.regex[1], base.regex[0]}
		}
		if !slices.Equal(pin.regex, want) {
			t.Fatalf("unexpected expression order for %s", pin.ID)
		}
		if len(want) == 0 {
			continue
		}
		check := func(expressions []string, expected error) {
			t.Helper()
			rule := Set{DomainSuffix: []string{pin.probe}, DomainRegex: expressions}
			raw, err := json.Marshal(map[string]any{"version": 2, "rules": []Set{rule}})
			if err != nil {
				t.Fatal(err)
			}
			src := fixture(pin.ID, raw, 1+len(expressions), pin.probe)
			src.Version, src.regex = ReviewedVersion, pin.regex
			if _, err := src.parse(raw); err != expected {
				t.Fatalf("%s: %v, want %v", pin.ID, err, expected)
			}
		}
		check(want, nil)
		check(nil, ErrInvalid)
		check([]string{".*"}, ErrInvalid)
		if len(want) > 1 {
			wrong := slices.Clone(want)
			wrong[0], wrong[1] = wrong[1], wrong[0]
			check(wrong, ErrInvalid)
		}
	}
	s := storeFor(t)
	for _, revision := range []string{"latest", ReviewedVersion[:8], strings.ToUpper(ReviewedVersion), ReviewedVersion + " ", strings.Repeat("a", 40)} {
		if ValidRevision(revision) {
			t.Fatalf("accepted %q", revision)
		}
		if data, err := ManageRevision(t.Context(), filepath.Join(s.dir, "unused"), "", revision); data != nil || err != ErrUnknown {
			t.Fatalf("inventory: %v", err)
		}
		if _, err := s.LoadRevision(t.Context(), "geoip:ru", revision); err != ErrUnknown {
			t.Fatalf("load: %v", err)
		}
	}
}
