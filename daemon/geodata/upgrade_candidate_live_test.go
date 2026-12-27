//go:build geo_live && geo_review

package geodata

import (
	"net/http"
	"testing"
)

// Fetch both revisions with the standard Store transport. The candidate is
// fetched again during installation after a deliberately corrupted replay.
func TestLiveGeoCandidateUpgrade(t *testing.T) {
	var pins []source
	for _, pin := range candidateCatalog {
		if pin.ID == "geosite:epicgames" || pin.ID == "geosite:google-play" {
			pins = append(pins, pin)
		}
	}
	if len(pins) != 2 {
		t.Fatal("missing live test pins")
	}
	checkGeoCandidateUpgrade(t, pins, func(*testing.T, source) http.RoundTripper {
		return downloadClient().Transport
	})
}
