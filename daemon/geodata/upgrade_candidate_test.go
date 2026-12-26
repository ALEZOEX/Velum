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

// Exercise an unsigned candidate offline. Only these tests accept the two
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

	checkGeoCandidateUpgrade(t, func(t *testing.T, pin source) http.RoundTripper {
		body, err := readSnapshot(root, pin)
		if err != nil {
			t.Fatal(err)
		}
		return candidateResponse(t, pin, string(body))
	})
}

func checkGeoCandidateUpgrade(t *testing.T, download func(*testing.T, source) http.RoundTripper) {
	t.Helper()
	const base = "45a96d80ce08dff8da0a4b8e3832ca5c6ebf0088"
	const candidate = "3136ff1071dc3189e43f31912dce6e48b63610ad"
	for _, tc := range []struct {
		id, digest     string
		regex, matches []string
		miss           string
	}{
		{
			"geosite:epicgames", "8594ab92bccb37b8cedd4680979081fcee78c7e6e1b9b79ce667331830b3f830",
			[]string{epicRegex[1], epicRegex[2], epicRegex[0]},
			[]string{"cdn7-epicgames-123.file.myqcloud.com", "epicgames-download1-12.file.myqcloud.com", "epicgames-download4.akamaized.net"},
			"epicgames-download44.akamaized.net",
		},
		{
			"geosite:google-play", "159e92ffacbe34587cdc2760c6fae6a3785dd2af4d50df59d47a49d75d1c1515",
			[]string{googleRegex[1], googleRegex[0]},
			[]string{"rr12---sn-ni5abcde.googlevideo.com", "r3.sn-j5o12345.xn--ngstr-lra8j.com"},
			"rr12---sn-ni5abcd.googlevideo.com",
		},
	} {
		t.Run(tc.id, func(t *testing.T) {
			old, ok := lookup(tc.id)
			if !ok || old.Version != base {
				t.Fatal("expected the original catalog revision")
			}
			next := old
			next.Version, next.SHA256 = candidate, tc.digest
			ctx, cancel := context.WithTimeout(t.Context(), 90*time.Second)
			defer cancel()
			s := storeFor(t)
			offline := s.client.Transport
			s.client.Transport = download(t, old)
			if err := s.Update(ctx, tc.id); err != nil {
				t.Fatal(err)
			}
			before, err := s.Load(ctx, tc.id)
			if err != nil {
				t.Fatal(err)
			}

			candidateTransport := download(t, next)
			s.client.Transport = candidateTransport
			body, err := s.fetch(ctx, next)
			if err != nil {
				t.Fatal("fetch candidate", err)
			}
			if _, err := next.parse(body); err != ErrInvalid {
				t.Fatalf("original ordered allowlist: %v", err)
			}
			next.regex = tc.regex
			targets, previous := []source{next}, history{tc.id: {old}}
			// A whitespace substitution preserves size and JSON semantics.
			corrupt := slices.Clone(body)
			corrupt[1] = ' '
			s.client.Transport = candidateResponse(t, next, string(corrupt))
			if data, err := s.manage(ctx, tc.id, targets, previous); err != ErrIntegrity || data != nil {
				t.Fatalf("corrupt response: %s, %v", data, err)
			}
			active, entry, err := s.active(ctx, next, old)
			if err != nil || entry != old.Entry || !reflect.DeepEqual(active, before) ||
				localItem(t, s, next, old) != installedItem(next.Entry, old.Entry) {
				t.Fatalf("predecessor after failed update: %+v, %v", entry, err)
			}

			s.client.Transport = candidateTransport
			want := installedItem(next.Entry, next.Entry)
			data, err := s.manage(ctx, tc.id, targets, previous)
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
			data, err = reopened.manage(ctx, tc.id, targets, previous)
			if err != nil || report(t, data) != want {
				t.Fatalf("offline retry: %s, %v", data, err)
			}
			// The production client must still see its own original rules.
			rollback, err := reopened.Load(ctx, tc.id)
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
				if _, err := reopened.Load(ctx, tc.id); err != ErrNotInstalled {
					t.Fatalf("missing predecessor: %v", err)
				}
				reopened.client.Transport = candidateResponse(t, old, string(original))
				if err := reopened.Update(ctx, tc.id); err != nil {
					t.Fatal(err)
				}
				reopened.client.Transport = offline
				if restored, err := reopened.Load(ctx, tc.id); err != nil || !reflect.DeepEqual(restored, before) {
					t.Fatalf("restored predecessor: %v", err)
				}
				if current, entry, err := reopened.active(ctx, next, old); err != nil || entry != next.Entry || !reflect.DeepEqual(current, after) {
					t.Fatalf("candidate after rollback: %+v, %v", entry, err)
				}
			})

			for i, expr := range after.DomainRegex {
				re := regexp.MustCompile(expr)
				if !re.MatchString(tc.matches[i]) || re.MatchString(tc.miss) {
					t.Errorf("unexpected behavior for %q", expr)
				}
			}
			slices.Sort(before.DomainSuffix)
			slices.Sort(after.DomainSuffix)
			slices.Sort(before.DomainRegex)
			slices.Sort(after.DomainRegex)
			if !reflect.DeepEqual(before, after) {
				t.Fatal("rules changed beyond the reviewed permutation")
			}
		})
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
