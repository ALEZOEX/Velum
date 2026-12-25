//go:build geo_archive

package geodata

import (
	"context"
	"io"
	"net/http"
	"os"
	"path/filepath"
	"reflect"
	"testing"
	"testing/iotest"
)

// VELUM_GEO_SNAPSHOTS holds <commit>/geo/{geosite/google,geoip/cn}.json
// for both releases. No request may leave the test, even on a cache miss.
func TestArchivedGeoUpgrade(t *testing.T) {
	dir := os.Getenv("VELUM_GEO_SNAPSHOTS")
	if !filepath.IsAbs(dir) {
		t.Fatal("set VELUM_GEO_SNAPSHOTS to an absolute directory containing both pinned releases")
	}
	root, err := os.OpenRoot(dir)
	if err != nil {
		t.Fatal(err)
	}
	defer root.Close()

	for _, old := range upgradePredecessors() {
		t.Run(old.ID, func(t *testing.T) {
			target, ok := lookup(old.ID)
			if !ok || target.Version == old.Version {
				t.Fatal("missing upgrade target")
			}
			s := storeFor(t)
			offline := s.client.Transport
			s.client.Transport = archiveTransport(t, root, old, false)
			ctx := t.Context()
			if err := s.update(ctx, old); err != nil {
				t.Fatal("install predecessor", err)
			}
			before, initial, err := s.active(ctx, target, old)
			if err != nil || initial != old.Entry {
				t.Fatalf("unexpected initial rules: %+v, %v", initial, err)
			}

			s.client.Transport = archiveTransport(t, root, target, true)
			targets, previous := []source{target}, history{target.ID: {old}}
			if data, err := s.manage(ctx, target.ID, targets, previous); err != ErrDownload || data != nil {
				t.Fatalf("interrupted download: %v %s", err, data)
			}
			active, entry, err := s.active(ctx, target, old)
			if err != nil || entry != old.Entry || !reflect.DeepEqual(active, before) ||
				localItem(t, s, target, old) != installedItem(target.Entry, old.Entry) {
				t.Fatalf("changed predecessor after interruption: %+v, %v", entry, err)
			}

			// Lose the successful reply. A new caller must discover the commit on
			// disk and safely retry without access to either upstream revision.
			s.client.Transport = archiveTransport(t, root, target, false)
			request, cancel := context.WithCancel(ctx)
			_, err = s.manage(request, target.ID, targets, previous)
			cancel()
			if err != nil {
				t.Fatal(err)
			}
			reopened, err := New(s.dir)
			if err != nil {
				t.Fatal(err)
			}
			reopened.client.Transport = offline
			want := installedItem(target.Entry, target.Entry)
			if got := localItem(t, reopened, target, old); got != want {
				t.Fatalf("lost committed update: %+v", got)
			}
			data, err := reopened.manage(ctx, target.ID, targets, previous)
			if err != nil || report(t, data) != want {
				t.Fatalf("retry after lost reply: %v", err)
			}
			after, err := reopened.Load(ctx, target.ID)
			if err != nil {
				t.Fatal(err)
			}
			checkUpgradeDelta(t, target.ID, before, after)
			prior, err := reopened.load(ctx, old)
			if err != nil || !reflect.DeepEqual(before, prior) {
				t.Fatalf("previously loaded rules or approved predecessor changed: %v", err)
			}
		})
	}
}

func archiveTransport(t *testing.T, root *os.Root, pin source, interrupt bool) transport {
	t.Helper()
	return func(req *http.Request) (*http.Response, error) {
		if req.URL.String() != pin.url() {
			t.Fatalf("unexpected URL: %s", req.URL)
		}
		path := filepath.FromSlash(pin.sourcePath())
		info, err := root.Lstat(path)
		if err != nil || !info.Mode().IsRegular() || info.Size() != int64(pin.Size) {
			t.Fatalf("missing or invalid snapshot %s: %v", path, err)
		}
		file, err := root.Open(path)
		if err != nil {
			t.Fatal(err)
		}
		response := &http.Response{StatusCode: http.StatusOK, ContentLength: info.Size(), Body: file}
		if interrupt {
			firstHalf := io.LimitReader(file, info.Size()/2)
			response.Body = struct {
				io.Reader
				io.Closer
			}{io.MultiReader(firstHalf, iotest.ErrReader(io.ErrUnexpectedEOF)), file}
		}
		return response, nil
	}
}
