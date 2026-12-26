//go:build geo_review

package geodata

import (
	"net/http"
	"os"
	"path/filepath"
	"reflect"
	"regexp"
	"slices"
	"testing"
)

// Exercise an unsigned candidate offline. Only this test accepts the two
// reviewed permutations. Neither the catalog nor its history is modified.
func TestGeoCandidateUpgrade(t *testing.T) {
	const base = "45a96d80ce08dff8da0a4b8e3832ca5c6ebf0088"
	const candidate = "3136ff1071dc3189e43f31912dce6e48b63610ad"
	dir := os.Getenv("VELUM_GEO_SNAPSHOTS")
	if !filepath.IsAbs(dir) {
		t.Fatal("set VELUM_GEO_SNAPSHOTS to an absolute directory containing both snapshots")
	}
	root, err := os.OpenRoot(dir)
	if err != nil {
		t.Fatal(err)
	}
	defer root.Close()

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
			body, err := readSnapshot(root, next)
			if err != nil {
				t.Fatal(err)
			}
			if _, err := next.parse(body); err != ErrInvalid {
				t.Fatalf("original ordered allowlist: %v", err)
			}
			next.regex = tc.regex
			initial, err := readSnapshot(root, old)
			if err != nil {
				t.Fatal(err)
			}
			ctx := t.Context()
			s := storeFor(t)
			offline := s.client.Transport
			s.client.Transport = candidateResponse(t, old, string(initial))
			if err := s.Update(ctx, tc.id); err != nil {
				t.Fatal(err)
			}
			before, err := s.Load(ctx, tc.id)
			if err != nil {
				t.Fatal(err)
			}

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

			s.client.Transport = candidateResponse(t, next, string(body))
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
