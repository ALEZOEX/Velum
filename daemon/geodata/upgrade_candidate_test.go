//go:build geo_review

package geodata

import (
	"context"
	"net/http"
	"os"
	"path/filepath"
	"reflect"
	"regexp"
	"slices"
	"testing"
	"time"
)

// Exercise an unsigned candidate offline. These tests cover the two
// reviewed permutations. Neither the catalog nor its history is modified.
func TestGeoCandidateUpgrade(t *testing.T) {
	dir := os.Getenv("VELUM_GEO_SNAPSHOTS")
	if !filepath.IsAbs(dir) {
		t.Fatal("set VELUM_GEO_SNAPSHOTS to an absolute directory containing both snapshots")
	}
	root, err := os.OpenRoot(dir)
	if err != nil {
		t.Fatal(err)
	}
	defer root.Close()

	checkGeoCandidateUpgrade(t, reviewedCatalog[:], func(t *testing.T, pin source) http.RoundTripper {
		body, err := readSnapshot(root, pin)
		if err != nil {
			t.Fatal(err)
		}
		return candidateResponse(t, pin, string(body))
	})
}

func checkGeoCandidateUpgrade(t *testing.T, targets []source, download func(*testing.T, source) http.RoundTripper) {
	t.Helper()
	const base = "45a96d80ce08dff8da0a4b8e3832ca5c6ebf0088"
	for _, next := range targets {
		t.Run(next.ID, func(t *testing.T) {
			old, ok := lookup(next.ID)
			if !ok || old.Version != base || next.Version != ReviewedVersion || !next.validPin() || next.probe != old.probe {
				t.Fatal("invalid snapshot pair")
			}
			ctx, cancel := context.WithTimeout(t.Context(), 90*time.Second)
			defer cancel()
			s := storeFor(t)
			offline := s.client.Transport
			s.client.Transport = download(t, old)
			if err := s.Update(ctx, next.ID); err != nil {
				t.Fatal(err)
			}
			before, err := s.Load(ctx, next.ID)
			if err != nil {
				t.Fatal(err)
			}

			candidateTransport := download(t, next)
			s.client.Transport = candidateTransport
			body, err := s.fetch(ctx, next)
			if err != nil {
				t.Fatal("fetch candidate", err)
			}
			if _, err := next.parse(body); err != nil {
				t.Fatal("parse candidate", err)
			}
			if next.SHA256 != old.SHA256 {
				if _, err := s.LoadRevision(ctx, next.ID, ReviewedVersion); err != ErrNotInstalled {
					t.Fatalf("unexpected fallback to original snapshot: %v", err)
				}
			}
			if !slices.Equal(old.regex, next.regex) {
				wrong := next
				wrong.regex = old.regex
				if _, err := wrong.parse(body); err != ErrInvalid {
					t.Fatalf("original ordered allowlist: %v", err)
				}
			}
			targets, previous := []source{next}, history{next.ID: {old}}
			corrupt := slices.Clone(body)
			// A parseable whitespace change must fail even at the right size.
			i := slices.Index(corrupt, '\n')
			if i < 0 {
				t.Fatal("missing whitespace")
			}
			corrupt[i] = '\t'
			if next.SHA256 == old.SHA256 {
				// Reject corruption in an empty cache. A preinstalled identical
				// file must instead be reused without network or duplicate history.
				empty := storeFor(t)
				empty.client.Transport = candidateResponse(t, next, string(corrupt))
				if err := empty.update(ctx, next); err != ErrIntegrity {
					t.Fatalf("corrupt response: %v", err)
				}
				s.client.Transport = offline
				if err := s.update(ctx, next); err != nil {
					t.Fatal(err)
				}
				if got, err := s.load(ctx, next); err != nil || !reflect.DeepEqual(got, before) || localItem(t, s, next) != installedItem(next.Entry, next.Entry) {
					t.Fatalf("shared digest: %v", err)
				}
				return
			}
			s.client.Transport = candidateResponse(t, next, string(corrupt))
			if data, err := s.manage(ctx, next.ID, targets, previous); err != ErrIntegrity || data != nil {
				t.Fatalf("corrupt response: %s, %v", data, err)
			}
			active, entry, err := s.active(ctx, next, old)
			if err != nil || entry != old.Entry || !reflect.DeepEqual(active, before) ||
				localItem(t, s, next, old) != installedItem(next.Entry, old.Entry) {
				t.Fatalf("predecessor after failed update: %+v, %v", entry, err)
			}

			s.client.Transport = candidateTransport
			want := installedItem(next.Entry, next.Entry)
			data, err := s.manage(ctx, next.ID, targets, previous)
			if err != nil || report(t, data) != want {
				t.Fatalf("retry: %s, %v", data, err)
			}
			reopened, err := New(s.dir)
			if err != nil {
				t.Fatal(err)
			}
			reopened.client.Transport = offline
			after, entry, err := reopened.active(ctx, next, old)
			if err != nil || entry != next.Entry {
				t.Fatalf("restart: %+v, %v", entry, err)
			}
			selected, err := reopened.LoadRevision(ctx, next.ID, ReviewedVersion)
			if err != nil || !reflect.DeepEqual(selected, after) {
				t.Fatalf("explicit selection: %v", err)
			}
			data, err = reopened.manage(ctx, next.ID, targets, previous)
			if err != nil || report(t, data) != want {
				t.Fatalf("offline retry: %s, %v", data, err)
			}
			// The production client must still see its own original rules.
			rollback, err := reopened.Load(ctx, next.ID)
			if err != nil || !reflect.DeepEqual(rollback, before) {
				t.Fatalf("rollback: %v", err)
			}

			t.Run("rollback without cached predecessor", func(t *testing.T) {
				// A build pinned to the original order must not discover the
				// candidate, even when it is the only file left in the cache.
				path := filepath.Join(reopened.dir, old.SHA256+".json")
				original, err := os.ReadFile(path)
				if err != nil {
					t.Fatal(err)
				}
				if err := os.Remove(path); err != nil {
					t.Fatal(err)
				}
				if _, err := reopened.Load(ctx, next.ID); err != ErrNotInstalled {
					t.Fatalf("missing predecessor: %v", err)
				}
				reopened.client.Transport = candidateResponse(t, old, string(original))
				if err := reopened.Update(ctx, next.ID); err != nil {
					t.Fatal(err)
				}
				reopened.client.Transport = offline
				if restored, err := reopened.Load(ctx, next.ID); err != nil || !reflect.DeepEqual(restored, before) {
					t.Fatalf("restored predecessor: %v", err)
				}
				if current, entry, err := reopened.active(ctx, next, old); err != nil || entry != next.Entry || !reflect.DeepEqual(current, after) {
					t.Fatalf("candidate after rollback: %+v, %v", entry, err)
				}
			})

			checkCandidateRules(t, next.ID, before, after)
		})
	}
}

func checkCandidateRules(t *testing.T, id string, before, after Set) {
	t.Helper()
	var matches []string
	var miss string
	switch id {
	case "geosite:epicgames":
		matches = []string{"cdn7-epicgames-123.file.myqcloud.com", "epicgames-download1-12.file.myqcloud.com", "epicgames-download4.akamaized.net"}
		miss = "epicgames-download44.akamaized.net"
	case "geosite:google", "geosite:google-play":
		matches = []string{"rr12---sn-ni5abcde.googlevideo.com", "r3.sn-j5o12345.xn--ngstr-lra8j.com"}
		miss = "rr12---sn-ni5abcd.googlevideo.com"
		if id == "geosite:google" {
			for _, name := range []string{"ai.dev", "doubleclick.ne.jp", "g.ai", "youtube-3rd-party.com"} {
				if slices.Contains(before.DomainSuffix, name) || !slices.Contains(after.DomainSuffix, name) {
					t.Errorf("missing Google delta: %s", name)
				}
			}
		}
	case "geosite:category-ads":
		for _, name := range []string{"51.la", "data.flurry.com"} {
			if !slices.Contains(before.DomainSuffix, name) || slices.Contains(after.DomainSuffix, name) {
				t.Errorf("missing removal: %s", name)
			}
		}
		if slices.Contains(before.DomainSuffix, "doubleclick.ne.jp") || !slices.Contains(after.DomainSuffix, "doubleclick.ne.jp") {
			t.Error("missing ads addition")
		}
		return
	case "geosite:win-spy":
		// Literal order alone changes here.
	default:
		return
	}
	if len(after.DomainRegex) != len(matches) {
		t.Fatal("unexpected expression count")
	}
	for i, expr := range after.DomainRegex {
		re := regexp.MustCompile(expr)
		if !re.MatchString(matches[i]) || re.MatchString(miss) {
			t.Errorf("unexpected behavior for %q", expr)
		}
	}
	slices.Sort(before.DomainRegex)
	slices.Sort(after.DomainRegex)
	if !slices.Equal(before.DomainRegex, after.DomainRegex) {
		t.Fatal("expressions changed beyond the reviewed permutation")
	}
	if id != "geosite:google" {
		slices.Sort(before.DomainSuffix)
		slices.Sort(after.DomainSuffix)
		if !reflect.DeepEqual(before, after) {
			t.Fatal("rules changed beyond the reviewed permutation")
		}
	}
}

func candidateResponse(t *testing.T, pin source, body string) transport {
	return func(req *http.Request) (*http.Response, error) {
		const host = "raw.githubusercontent.com"
		want := "https://" + host + "/MetaCubeX/meta-rules-dat/" + pin.sourcePath()
		if req.Method != http.MethodGet || req.Host != host || req.URL.String() != want {
			t.Fatalf("unexpected request: %s %s %s", req.Method, req.Host, req.URL)
		}
		return reply(body), nil
	}
}
