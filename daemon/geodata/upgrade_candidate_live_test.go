//go:build geo_live && geo_review

package geodata

import (
	"net/http"
	"testing"
)

// Fetch both revisions with the standard Store transport. The candidate is
// fetched again during installation after a deliberately corrupted replay.
func TestLiveGeoCandidateUpgrade(t *testing.T) {
	checkGeoCandidateUpgrade(t, func(*testing.T, source) http.RoundTripper {
		return downloadClient().Transport
	})
}
