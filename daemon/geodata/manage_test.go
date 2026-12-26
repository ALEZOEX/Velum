package geodata

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"os"
	"path/filepath"
	"runtime"
	"slices"
	"strings"
	"sync/atomic"
	"testing"
	"time"
)

const nextBody = `{"version":3,"rules":[{"domain_suffix":["example.org","next.example.org"]}]}`

// Synthetic approved releases allow exercising a migration even when upstream
// has published no newer trusted revision of the production catalog.
func migration(t *testing.T) (*Store, source, source) {
	t.Helper()
	s := storeFor(t)
	old := sampleSource()
	old.Version = strings.Repeat("a", 40)
	next := fixture(old.ID, []byte(nextBody), 2, old.probe)
	if err := s.publish(t.Context(), old, []byte(sample)); err != nil {
		t.Fatal(err)
	}
	return s, next, old
}

func report(t *testing.T, data []byte) inventoryItem {
	t.Helper()
	var response struct {
		Entries []inventoryItem `json:"entries"`
	}
	if err := json.Unmarshal(data, &response); err != nil || len(response.Entries) != 1 {
		t.Fatalf("inventory: %v, %d entries", err, len(response.Entries))
	}
	for _, field := range []string{"https://", "example.org", "domain_suffix"} {
		if bytes.Contains(data, []byte(field)) {
			t.Fatal("source location or contents in inventory")
		}
	}
	return response.Entries[0]
}

func localItem(t *testing.T, s *Store, next source, previous ...source) inventoryItem {
	t.Helper()
	data, err := s.manage(t.Context(), "", []source{next}, history{next.ID: previous})
	if err != nil {
		t.Fatal(err)
	}
	return report(t, data)
}

func TestApprovedUpgrade(t *testing.T) {
	s, next, old := migration(t)
	reader, err := New(s.dir)
	if err != nil {
		t.Fatal(err)
	}
	reader.client.Transport = transport(func(*http.Request) (*http.Response, error) {
		t.Error("second handle started an unexpected download")
		return nil, ErrDownload
	})
	prior := localItem(t, reader, next, old)
	if !prior.Installed || !prior.UpdateAvailable || prior.Entry != next.Entry ||
		prior.InstalledVersion != old.Version || prior.InstalledSHA256 != old.SHA256 {
		t.Fatalf("wrong pending upgrade: %+v", prior)
	}
	ctx, cancel := context.WithTimeout(t.Context(), 5*time.Second)
	defer cancel()
	var calls atomic.Int32
	start, release := make(chan struct{}), make(chan struct{})
	s.client.Transport = transport(func(req *http.Request) (*http.Response, error) {
		if req.URL.String() != next.url() || calls.Add(1) != 1 {
			return nil, ErrDownload
		}
		close(start)
		select {
		case <-release:
			return reply(nextBody), nil
		case <-req.Context().Done():
			return nil, req.Context().Err()
		}
	})
	type result struct {
		data []byte
		err  error
	}
	done := make(chan result, 4)
	for range cap(done) {
		go func() {
			data, err := s.manage(ctx, next.ID, []source{next}, history{next.ID: {old}})
			done <- result{data, err}
		}()
	}
	select {
	case <-start:
	case <-ctx.Done():
		t.Fatal(ctx.Err())
	}
	if localItem(t, reader, next, old) != prior {
		t.Fatal("partially downloaded data visible")
	}
	// Another handle for this directory must wait for the in-flight install.
	// Its cancellation must leave both the download and prior pin intact.
	queued, abort := context.WithTimeout(ctx, 100*time.Millisecond)
	defer abort()
	if err := reader.update(queued, next); err != context.DeadlineExceeded {
		t.Errorf("second handle bypassed the update queue: %v", err)
	}
	close(release)
	for range cap(done) {
		r := <-done
		if r.err != nil {
			t.Fatal(r.err)
		}
		current := report(t, r.data)
		if current.Entry != next.Entry || !current.Installed || current.UpdateAvailable ||
			current.InstalledVersion != next.Version || current.InstalledSHA256 != next.SHA256 {
			t.Fatalf("wrong completed upgrade: %+v", current)
		}
	}
	set, active, err := reader.active(ctx, next, old)
	if err != nil || active != next.Entry || len(set.DomainSuffix) != 2 || calls.Load() != 1 {
		t.Fatalf("active after publish: %v %v, downloads=%d", active, err, calls.Load())
	}
	// A rollback to a build pinned to the previous version can still load it.
	if _, err := reader.load(ctx, old); err != nil {
		t.Fatalf("lost previous verified file: %v", err)
	}
	if runtime.GOOS != "windows" {
		for _, src := range []source{old, next} {
			info, err := os.Stat(filepath.Join(s.dir, src.SHA256+".json"))
			if err != nil || info.Mode().Perm() != 0600 {
				t.Fatal("unsafe mode after publish")
			}
		}
	}
}

func TestFailedUpgradeKeepsPreviousPin(t *testing.T) {
	for _, test := range []struct {
		name string
		want error
	}{
		{"wrong digest", ErrIntegrity}, {"unsupported schema", ErrInvalid},
		{"cancelled", context.Canceled}, {"offline", ErrDownload},
	} {
		t.Run(test.name, func(t *testing.T) {
			s, next, old := migration(t)
			ctx, cancel := context.WithCancel(t.Context())
			defer cancel()
			body := nextBody
			switch test.want {
			case ErrIntegrity:
				body = strings.ToUpper(body)
			case ErrInvalid:
				body = strings.Replace(body, "domain_suffix", "unsupported", 1)
				next = fixture(next.ID, []byte(body), 2, next.probe)
			}
			s.client.Transport = transport(func(*http.Request) (*http.Response, error) {
				if test.want == context.Canceled {
					cancel()
				}
				if test.want == ErrDownload {
					return nil, errors.New("private upstream failure")
				}
				return reply(body), nil
			})
			data, err := s.manage(ctx, next.ID, []source{next}, history{next.ID: {old}})
			if data != nil || !errors.Is(err, test.want) {
				t.Fatalf("upgrade result: %v %s", err, data)
			}
			installed := localItem(t, s, next, old)
			if !installed.Installed || !installed.UpdateAvailable || installed.InstalledSHA256 != old.SHA256 {
				t.Fatalf("lost previous version: %+v", installed)
			}
			files, err := os.ReadDir(s.dir)
			if err != nil || len(files) != 1 || files[0].Name() != old.SHA256+".json" {
				t.Fatal("unexpected file after failure")
			}
		})
	}
}

func TestNoImplicitDowngradeOrDiscovery(t *testing.T) {
	s, next, old := migration(t)
	other := old
	other.ID = "geosite:other"
	sameRevision, malformed, missing := old, old, old
	sameRevision.Version = next.Version
	malformed.Version = "moving-branch"
	missing.SHA256 = ""
	for _, untrusted := range []source{other, sameRevision, malformed, missing} {
		item := localItem(t, s, next, untrusted, old)
		if item != (inventoryItem{Entry: next.Entry, LocalError: "invalid"}) {
			t.Fatalf("invalid history did not stop selection: %+v", item)
		}
	}
	path := filepath.Join(s.dir, next.SHA256+".json")
	if err := os.WriteFile(path, []byte(strings.ToUpper(nextBody)), 0600); err != nil {
		t.Fatal(err)
	}
	if _, _, err := s.active(t.Context(), next, old); err != ErrIntegrity {
		t.Fatalf("failed to reject corrupt current version: %v", err)
	}
	if item := localItem(t, s, next, old); item.Installed || item.UpdateAvailable {
		t.Fatal("downgraded after current data corruption")
	}
	if err := os.Remove(path); err != nil {
		t.Fatal(err)
	}
	if runtime.GOOS != "windows" {
		oldPath := filepath.Join(s.dir, old.SHA256+".json")
		if err := os.Chmod(oldPath, 0644); err != nil {
			t.Fatal(err)
		}
		if _, _, err := s.active(t.Context(), next, old); err != ErrCache {
			t.Fatalf("public predecessor accepted: %v", err)
		}
	}
}

func TestInterruptedRepairKeepsOtherDatasetAvailable(t *testing.T) {
	s, site, priorSite := migration(t)
	const (
		before = `{"version":3,"rules":[{"ip_cidr":["192.0.2.0/24"]}]}`
		after  = `{"version":3,"rules":[{"ip_cidr":["192.0.2.0/24","2001:db8::/32"]}]}`
	)
	ip := fixture("geoip:test", []byte(after), 2, "192.0.2.0/24")
	priorIP := fixture(ip.ID, []byte(before), 1, ip.probe)
	priorIP.Version = priorSite.Version
	if err := s.publish(t.Context(), priorIP, []byte(before)); err != nil {
		t.Fatal(err)
	}
	// A parseable but altered file must block fallback until a verified repair.
	damaged := strings.Replace(after, "2001:db8", "2001:db9", 1)
	path := filepath.Join(s.dir, ip.SHA256+".json")
	if err := os.WriteFile(path, []byte(damaged), 0600); err != nil {
		t.Fatal(err)
	}
	targets := []source{site, ip}
	previous := history{site.ID: {priorSite}, ip.ID: {priorIP}}
	reader, err := New(s.dir)
	if err != nil {
		t.Fatal(err)
	}
	reader.client.Transport = s.client.Transport // Keep the independent reader offline.
	check := func(data []byte, wantIP inventoryItem) {
		t.Helper()
		var result struct{ Entries []inventoryItem }
		if err := json.Unmarshal(data, &result); err != nil || len(result.Entries) != 2 ||
			result.Entries[0] != installedItem(site.Entry, priorSite.Entry) || result.Entries[1] != wantIP {
			t.Fatalf("inventory: %s (%v)", data, err)
		}
	}
	checkDamaged := func() {
		t.Helper()
		data, err := reader.manage(t.Context(), "", targets, previous)
		if err != nil {
			t.Fatal(err)
		}
		check(data, inventoryItem{Entry: ip.Entry, LocalError: "integrity"})
		if _, _, err := reader.active(t.Context(), ip, priorIP); err != ErrIntegrity {
			t.Fatalf("corrupt target or silent downgrade: %v", err)
		}
		if raw, err := os.ReadFile(path); err != nil || string(raw) != damaged {
			t.Fatalf("partial download replaced the target: %q, %v", raw, err)
		}
	}

	ctx, cancel := context.WithTimeout(t.Context(), 5*time.Second)
	defer cancel()
	body, stream := io.Pipe()
	defer body.Close()
	defer stream.Close()
	context.AfterFunc(ctx, func() { stream.CloseWithError(ctx.Err()) })
	s.client.Transport = transport(func(*http.Request) (*http.Response, error) {
		return &http.Response{StatusCode: 200, ContentLength: int64(len(after)), Body: body}, nil
	})
	done := make(chan error, 1)
	go func() {
		_, err := s.manage(ctx, ip.ID, targets, previous)
		done <- err
	}()
	// Pipe writes complete only after the downloader has read the fragment.
	if _, err := io.WriteString(stream, after[:len(after)/2]); err != nil {
		t.Fatal(err)
	}
	checkDamaged()
	cancel()
	if err := <-done; !errors.Is(err, context.Canceled) {
		t.Fatalf("interrupted repair: %v", err)
	}
	checkDamaged()

	s.client.Transport = transport(func(*http.Request) (*http.Response, error) { return reply(after), nil })
	data, err := s.manage(t.Context(), ip.ID, targets, previous)
	if err != nil {
		t.Fatal(err)
	}
	check(data, installedItem(ip.Entry, ip.Entry))
	set, active, err := reader.active(t.Context(), ip, priorIP)
	if err != nil || active != ip.Entry || len(set.IPCIDR) != 2 || set.IPCIDR[1] != "2001:db8::/32" {
		t.Fatalf("repaired GeoIP: %+v %+v %v", active, set, err)
	}
	if _, err := reader.load(t.Context(), priorIP); err != nil {
		t.Fatalf("lost approved predecessor: %v", err)
	}
}

func TestInterruptedPublication(t *testing.T) {
	for _, test := range []struct {
		name   string
		want   error
		repair bool
	}{
		{"cancel after staging", context.Canceled, false},
		{"poison staged data", ErrCache, false},
		{"cancel repair", context.Canceled, true},
	} {
		t.Run(test.name, func(t *testing.T) {
			s, next, old := migration(t)
			ctx, cancel := context.WithTimeout(t.Context(), 5*time.Second)
			defer cancel()
			reader, err := New(s.dir)
			if err != nil {
				t.Fatal(err)
			}
			running, active, err := reader.active(ctx, next, old)
			if err != nil || active != old.Entry {
				t.Fatalf("initial connection: %v %v", active, err)
			}
			if test.repair {
				path := filepath.Join(s.dir, next.SHA256+".json")
				if err := os.WriteFile(path, []byte(strings.ToUpper(nextBody)), 0600); err != nil {
					t.Fatal(err)
				}
			}
			file, err := verifyFile(next, []byte(nextBody))
			if err != nil {
				t.Fatal(err)
			}
			install := func(ctx context.Context) ([]byte, error) {
				return s.manageFile(ctx, next.ID, []source{next}, history{next.ID: {old}}, file)
			}
			done := make(chan error, 1)
			type observation struct {
				entry Entry
				err   error
			}
			observed := make(chan observation, 1)
			func() {
				// Stop publication at the exclusive commit lock. A read of
				// the complete staged file is the signal to interrupt it.
				cacheFiles.RLock()
				defer cacheFiles.RUnlock()
				go func() {
					data, err := install(ctx)
					if data != nil {
						t.Errorf("inventory returned for interrupted install: %s", data)
					}
					done <- err
				}()
				for {
					files, err := os.ReadDir(s.dir)
					if err != nil {
						t.Fatal(err)
					}
					for _, file := range files {
						if !strings.HasPrefix(file.Name(), ".geodata-") {
							continue
						}
						path := filepath.Join(s.dir, file.Name())
						data, err := os.ReadFile(path)
						if err != nil || string(data) != nextBody {
							continue
						}
						// A separate handle can be waiting behind the publisher.
						go func() {
							_, entry, err := reader.active(t.Context(), next, old)
							observed <- observation{entry, err}
						}()
						if test.want == context.Canceled {
							cancel()
						} else if err := os.WriteFile(path, []byte(strings.ToUpper(nextBody)), 0600); err != nil {
							t.Fatal(err)
						}
						return
					}
					select {
					case <-ctx.Done():
						t.Fatal(ctx.Err())
					case err := <-done:
						t.Fatalf("premature publication: %v", err)
					case <-time.After(time.Millisecond):
					}
				}
			}()
			if err := <-done; !errors.Is(err, test.want) {
				t.Fatalf("publication: %v", err)
			}
			want := installedItem(next.Entry, old.Entry)
			wantRead := observation{old.Entry, nil}
			wantFiles := 1
			if test.repair {
				want = inventoryItem{Entry: next.Entry, LocalError: "integrity"}
				wantRead = observation{Entry{}, ErrIntegrity}
				wantFiles++
			}
			if got := <-observed; got != wantRead {
				t.Fatalf("concurrent connection saw %+v, want %+v", got, wantRead)
			}
			if item := localItem(t, reader, next, old); item != want {
				t.Fatalf("after interruption: %+v, want %+v", item, want)
			}
			files, err := os.ReadDir(s.dir)
			if err != nil || len(files) != wantFiles {
				t.Fatal("abandoned temporary or unverified file")
			}
			data, err := install(t.Context())
			if err != nil || report(t, data) != installedItem(next.Entry, next.Entry) {
				t.Fatalf("offline retry: %v", err)
			}
			fresh, active, err := reader.active(t.Context(), next, old)
			if err != nil || active != next.Entry || !slices.Equal(fresh.DomainSuffix, []string{"example.org", "next.example.org"}) {
				t.Fatalf("new connection: %+v %v %v", fresh, active, err)
			}
			if !slices.Equal(running.DomainSuffix, []string{"example.org"}) {
				t.Fatalf("existing connection changed: %+v", running)
			}
		})
	}
}

func TestManageQueueCancellation(t *testing.T) {
	dir := filepath.Join(t.TempDir(), "cache")
	updateSlot <- struct{}{}
	defer func() { <-updateSlot }()
	ctx, cancel := context.WithCancel(t.Context())
	cancel()
	if data, err := Manage(ctx, dir, "geosite:telegram"); err != context.Canceled || data != nil {
		t.Fatalf("queued cancellation returned %v %v", err, data)
	}
	if _, err := os.Stat(dir); !errors.Is(err, os.ErrNotExist) {
		t.Fatal("cancelled request touched the cache")
	}
}

func TestSkippedReleases(t *testing.T) {
	s, target, oldest := migration(t)
	const body = `{"version":3,"rules":[{"domain_suffix":["example.org"],"domain_regex":["^cdn[0-9]+[.]example[.]org$"]}]}`
	middle := fixture(target.ID, []byte(body), 2, oldest.probe)
	middle.Version = strings.Repeat("b", 40)
	middle.regex = []string{"^cdn[0-9]+[.]example[.]org$"}
	previous := history{target.ID: {middle, oldest}}
	check := func(want source) {
		t.Helper()
		got := localItem(t, s, target, previous[target.ID]...)
		if !got.Installed || got.InstalledVersion != want.Version || got.InstalledSHA256 != want.SHA256 ||
			got.UpdateAvailable != (want.Version != target.Version) || got.LocalError != "" {
			t.Fatalf("inventory %+v, want %s", got, want.Version)
		}
	}
	// The user skipped the middle release. A revoked oldest pin is invisible.
	check(oldest)
	if got := localItem(t, s, target, middle); got.Installed || got.LocalError != "" {
		t.Fatalf("unexpected adoption of an omitted pin: %+v", got)
	}
	if err := s.publish(t.Context(), middle, []byte(body)); err != nil {
		t.Fatal(err)
	}
	check(middle)
	if set, _, err := s.active(t.Context(), target, middle, oldest); err != nil ||
		len(set.DomainRegex) != 1 || set.DomainRegex[0] != middle.regex[0] {
		t.Fatalf("wrong policy for intermediate revision: %+v, %v", set, err)
	}
	wrongPolicy := middle
	wrongPolicy.regex = target.regex
	if got := localItem(t, s, target, wrongPolicy, oldest); got.Installed || got.LocalError != "invalid" {
		t.Fatalf("adopted mismatched expressions or downgraded: %+v", got)
	}
	var calls int
	s.client.Transport = transport(func(req *http.Request) (*http.Response, error) {
		calls++
		if req.URL.String() != target.url() {
			t.Fatalf("downloaded a predecessor: %s", req.URL)
		}
		if calls == 1 {
			return reply(nextBody[:len(nextBody)/2]), nil
		}
		return reply(nextBody), nil
	})
	if data, err := s.manage(t.Context(), target.ID, []source{target}, previous); err != ErrIntegrity || data != nil {
		t.Fatalf("truncated upgrade: %s %v", data, err)
	}
	check(middle)
	if _, err := s.manage(t.Context(), target.ID, []source{target}, previous); err != nil {
		t.Fatal(err)
	}
	check(target)
	for _, prior := range previous[target.ID] {
		if _, err := s.load(t.Context(), prior); err != nil {
			t.Fatalf("lost prior release %s: %v", prior.Version, err)
		}
	}
	// An unchanged source in a different commit already satisfies its pin.
	sameBytes := target
	sameBytes.Version = strings.Repeat("c", 40)
	if err := s.update(t.Context(), sameBytes); err != nil || calls != 2 {
		t.Fatalf("cache hit: err %v, downloads %d", err, calls)
	}
	if got := localItem(t, s, sameBytes); got.InstalledVersion != sameBytes.Version || got.UpdateAvailable {
		t.Fatalf("unchanged source reported stale: %+v", got)
	}
}

func TestBrokenIntermediatePreventsDowngrade(t *testing.T) {
	for _, test := range []struct {
		name string
		want error
		code string
	}{
		{"wrong digest", ErrIntegrity, "integrity"},
		{"unsafe cache entry", ErrCache, "cache"},
		{"wrong probe", ErrInvalid, "invalid"},
	} {
		t.Run(test.name, func(t *testing.T) {
			s, target, oldest := migration(t)
			body := strings.Replace(nextBody, "next.", "previous.", 1)
			middle := fixture(target.ID, []byte(body), 2, target.probe)
			middle.Version = strings.Repeat("b", 40)
			path := filepath.Join(s.dir, middle.SHA256+".json")
			var err error
			switch test.want {
			case ErrIntegrity:
				err = os.WriteFile(path, []byte(strings.ToUpper(body)), 0600)
			case ErrCache:
				err = os.Mkdir(path, 0700)
			case ErrInvalid:
				middle.probe = "wrong.example.org"
				err = os.WriteFile(path, []byte(body), 0600)
			}
			if err != nil {
				t.Fatal(err)
			}
			if _, _, err := s.active(t.Context(), target, middle, oldest); err != test.want {
				t.Fatalf("lookup: got %v, want %v", err, test.want)
			}
			got := localItem(t, s, target, middle, oldest)
			if got != (inventoryItem{Entry: target.Entry, LocalError: test.code}) {
				t.Fatalf("unexpected inventory: %+v", got)
			}
			if _, err := s.load(t.Context(), oldest); err != nil {
				t.Fatalf("lost older file: %v", err)
			}
		})
	}
}

func TestManageInventoryDuringDownload(t *testing.T) {
	s := storeFor(t)
	target := catalog[0]
	path := filepath.Join(s.dir, target.SHA256+".json")
	if err := os.WriteFile(path, []byte("damaged local payload"), 0600); err != nil {
		t.Fatal(err)
	}
	// A stalled download owns the update slot, not the local file lock.
	updateSlot <- struct{}{}
	defer func() { <-updateSlot }()
	ctx, cancel := context.WithTimeout(t.Context(), 2*time.Second)
	defer cancel()
	data, err := Manage(ctx, s.dir, "")
	if err != nil {
		t.Fatalf("inventory blocked behind download: %v", err)
	}
	if bytes.Contains(data, []byte(s.dir)) || bytes.Contains(data, []byte("damaged local payload")) {
		t.Fatal("local cache details exposed by inventory")
	}
	var report struct{ Entries []inventoryItem }
	if err := json.Unmarshal(data, &report); err != nil || len(report.Entries) != len(catalog) {
		t.Fatalf("inventory: %v, %d entries", err, len(report.Entries))
	}
	for i, entry := range report.Entries {
		want := inventoryItem{Entry: catalog[i].Entry}
		if entry.ID == target.ID {
			want.LocalError = "integrity"
		}
		if entry != want {
			t.Fatalf("unexpected status: %+v", entry)
		}
	}
}

func TestConcurrentUpgradeAfterFailedDownload(t *testing.T) {
	first, next, old := migration(t)
	second, err := New(first.dir)
	if err != nil {
		t.Fatal(err)
	}
	ctx, cancel := context.WithTimeout(t.Context(), 5*time.Second)
	defer cancel()

	// Either handle may win the install slot. Fail the first download and
	// check what a new connection would see before the retry can publish.
	var calls atomic.Int32
	download := transport(func(req *http.Request) (*http.Response, error) {
		switch calls.Add(1) {
		case 1:
			return reply(nextBody[:len(nextBody)/2]), nil
		case 2:
			if _, active, err := first.active(req.Context(), next, old); err != nil || active != old.Entry {
				t.Errorf("after failed download: active=%v err=%v", active, err)
			}
			return reply(nextBody), nil
		default:
			return nil, ErrDownload
		}
	})
	first.client.Transport, second.client.Transport = download, download
	start := make(chan struct{})
	done := make(chan error, 2)
	for _, store := range []*Store{first, second} {
		go func() {
			<-start
			done <- store.update(ctx, next)
		}()
	}
	close(start)
	a, b := <-done, <-done
	if !((a == ErrIntegrity && b == nil) || (a == nil && b == ErrIntegrity)) || calls.Load() != 2 {
		t.Fatalf("updates: %v, %v; downloads=%d", a, b, calls.Load())
	}
	for _, store := range []*Store{first, second} {
		if _, active, err := store.active(ctx, next, old); err != nil || active != next.Entry {
			t.Fatalf("after retry: active=%v err=%v", active, err)
		}
		if _, err := store.load(ctx, old); err != nil {
			t.Fatalf("rollback unavailable: %v", err)
		}
	}
}
