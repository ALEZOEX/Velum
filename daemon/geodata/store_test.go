package geodata

import (
	"context"
	"errors"
	"io"
	"net/http"
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"sync/atomic"
	"testing"
	"time"
)

const sample = `{"version":2,"rules":[{"domain_suffix":["example.org"]}]}`

func sampleSource() source {
	return fixture("geosite:test", []byte(sample), 1, "example.org")
}

func storeFor(t *testing.T) *Store {
	t.Helper()
	s, err := New(filepath.Join(t.TempDir(), "geo"))
	if err != nil {
		t.Fatal(err)
	}
	s.client.Transport = transport(func(*http.Request) (*http.Response, error) {
		return nil, errors.New("unexpected request")
	})
	return s
}

type transport func(*http.Request) (*http.Response, error)

func (fn transport) RoundTrip(req *http.Request) (*http.Response, error) { return fn(req) }

func reply(body string) *http.Response {
	return &http.Response{StatusCode: 200, ContentLength: -1, Header: make(http.Header), Body: io.NopCloser(strings.NewReader(body))}
}

func TestNew(t *testing.T) {
	if _, err := New("relative"); !errors.Is(err, ErrCache) {
		t.Fatalf("relative directory accepted: %v", err)
	}
	parent := t.TempDir()
	path := filepath.Join(parent, "file")
	if err := os.WriteFile(path, []byte("other"), 0600); err != nil {
		t.Fatal(err)
	}
	if _, err := New(path); !errors.Is(err, ErrCache) {
		t.Fatalf("regular file accepted: %v", err)
	}
	s := storeFor(t)
	if _, err := New(s.dir); err != nil {
		t.Fatalf("reopening cache: %v", err)
	}
	if runtime.GOOS == "windows" {
		return
	}
	if err := os.Chmod(s.dir, 0755); err != nil {
		t.Fatal(err)
	}
	if _, err := New(s.dir); !errors.Is(err, ErrCache) {
		t.Fatal("public directory accepted")
	}
}

func TestLoadAndUpdateGuards(t *testing.T) {
	s := storeFor(t)
	ctx := t.Context()
	const id = "geosite:telegram"
	if s.Installed(ctx, id) {
		t.Fatal("empty cache reported installed")
	}
	if _, err := s.Load(ctx, id); err != ErrNotInstalled {
		t.Fatalf("missing: %v", err)
	}
	for _, bad := range []string{"", "..", "https://example.org", "geosite:../foo", "geoip:ru?name=test"} {
		if _, err := s.Load(ctx, bad); err != ErrUnknown {
			t.Errorf("%q load: %v", bad, err)
		}
		if err := s.Update(ctx, bad); err != ErrUnknown {
			t.Errorf("%q update: %v", bad, err)
		}
	}
	cancelled, cancel := context.WithCancel(ctx)
	cancel()
	if err := s.Update(cancelled, id); err != context.Canceled {
		t.Fatal(err)
	}
	if _, err := s.Load(cancelled, id); err != context.Canceled {
		t.Fatal(err)
	}
}

func TestUpdateCacheAndRepair(t *testing.T) {
	s, src := storeFor(t), sampleSource()
	ctx := t.Context()
	var calls int
	s.client.Transport = transport(func(req *http.Request) (*http.Response, error) {
		calls++
		if req.URL.String() != src.url() || req.Method != http.MethodGet || len(req.Header) != 0 {
			t.Errorf("unexpected upstream request %v", req)
		}
		return reply(sample), nil
	})
	if err := s.update(ctx, src); err != nil {
		t.Fatal(err)
	}
	got, err := s.load(ctx, src)
	if err != nil || len(got.DomainSuffix) != 1 || got.DomainSuffix[0] != "example.org" {
		t.Fatalf("load: %#v %v", got, err)
	}
	got.DomainSuffix[0] = "mutated"
	cache, err := New(s.dir)
	if err != nil {
		t.Fatal(err)
	}
	got, err = cache.load(ctx, src)
	if err != nil || got.DomainSuffix[0] != "example.org" {
		t.Fatalf("reopened store: %#v %v", got, err)
	}
	if err = s.update(ctx, src); err != nil || calls != 1 {
		t.Fatalf("cache hit: %d %v", calls, err)
	}
	path := filepath.Join(s.dir, src.SHA256+".json")
	data, err := os.ReadFile(path)
	if err != nil || string(data) != sample {
		t.Fatalf("source changed: %q, %v", data, err)
	}
	data[0] = '!'
	if err = os.WriteFile(path, data, 0600); err != nil {
		t.Fatal(err)
	}
	if _, err = s.load(ctx, src); err != ErrIntegrity {
		t.Fatalf("corrupt cache: %v", err)
	}
	if err = s.update(ctx, src); err != nil || calls != 2 {
		t.Fatalf("repair: %d %v", calls, err)
	}
	if _, err = s.load(ctx, src); err != nil {
		t.Fatal(err)
	}
}

func TestUpdateRejectsInvalidResponses(t *testing.T) {
	for _, test := range []struct {
		name  string
		setup func(*http.Response)
		want  error
	}{
		{"redirect", func(r *http.Response) { r.StatusCode = 302; r.Header.Set("Location", "https://other.invalid/private") }, ErrDownload},
		{"not found", func(r *http.Response) { r.StatusCode = 404 }, ErrDownload},
		{"compressed", func(r *http.Response) { r.Header.Set("Content-Encoding", "gzip") }, ErrDownload},
		{"length", func(r *http.Response) { r.ContentLength = MaxSize + 1 }, ErrIntegrity},
		{"oversize stream", func(r *http.Response) { r.Body = io.NopCloser(strings.NewReader(strings.Repeat("x", MaxSize+1))) }, ErrIntegrity},
		{"empty", func(r *http.Response) { r.Body = http.NoBody }, ErrIntegrity},
		{"corrupt", func(r *http.Response) { r.Body = io.NopCloser(strings.NewReader(strings.ToUpper(sample))) }, ErrIntegrity},
	} {
		t.Run(test.name, func(t *testing.T) {
			s, src := storeFor(t), sampleSource()
			ctx := t.Context()
			prev := filepath.Join(s.dir, strings.Repeat("b", 64)+".json")
			if err := os.WriteFile(prev, []byte("previous"), 0600); err != nil {
				t.Fatal(err)
			}
			calls := 0
			s.client.Transport = transport(func(*http.Request) (*http.Response, error) { calls++; r := reply(sample); test.setup(r); return r, nil })
			if retry, err := s.updateWithRetryHint(ctx, src); retry || err != test.want || calls != 1 {
				t.Fatalf("update: %v, retry: %v, attempts: %d", err, retry, calls)
			}
			files, err := os.ReadDir(s.dir)
			if err != nil || len(files) != 1 {
				t.Fatalf("leftovers: %v %v", files, err)
			}
			old, err := os.ReadFile(prev)
			if err != nil || string(old) != "previous" {
				t.Fatal("lost prior revision")
			}
		})
	}
}

func TestUpdateChecksSemanticsBeforeCommit(t *testing.T) {
	s := storeFor(t)
	const invalid = `{"version":2,"rules":[{"domain_suffix":["test.org"],"invert":true}]}`
	src := fixture("geosite:test", []byte(invalid), 1, "test.org")
	s.client.Transport = transport(func(*http.Request) (*http.Response, error) { return reply(invalid), nil })
	if retry, err := s.updateWithRetryHint(t.Context(), src); retry || err != ErrInvalid {
		t.Fatalf("update: %v, retry: %v", err, retry)
	}
	if _, err := s.load(t.Context(), src); err != ErrNotInstalled {
		t.Fatal("invalid source published")
	}
}

func TestUpdateCancellation(t *testing.T) {
	s, src := storeFor(t), sampleSource()
	entered := make(chan struct{})
	s.client.Transport = transport(func(req *http.Request) (*http.Response, error) {
		close(entered)
		<-req.Context().Done()
		return nil, req.Context().Err()
	})
	ctx, cancel := context.WithTimeout(t.Context(), 5*time.Second)
	defer cancel()
	result := make(chan error, 1)
	go func() { result <- s.update(ctx, src) }()
	select {
	case <-entered:
	case <-ctx.Done():
		t.Fatal("request did not start")
	}
	queued, abort := context.WithCancel(ctx)
	abort()
	if err := s.update(queued, src); err != context.Canceled {
		t.Errorf("queued request: %v", err)
	}
	cancel()
	if err := <-result; err != context.Canceled {
		t.Fatal(err)
	}
	if _, err := s.load(t.Context(), src); err != ErrNotInstalled {
		t.Fatal("cancelled file visible")
	}
}

func TestConcurrentUpdate(t *testing.T) {
	s, src := storeFor(t), sampleSource()
	var calls atomic.Int32
	s.client.Transport = transport(func(*http.Request) (*http.Response, error) {
		calls.Add(1)
		return reply(sample), nil
	})
	ctx, cancel := context.WithTimeout(t.Context(), 5*time.Second)
	defer cancel()
	const count = 16
	result := make(chan error, count)
	for range count {
		go func() {
			err := s.update(ctx, src)
			if err == nil {
				_, err = s.load(ctx, src)
			}
			result <- err
		}()
	}
	for range count {
		if err := <-result; err != nil {
			t.Error(err)
		}
	}
	if calls.Load() != 1 {
		t.Fatalf("downloads: %d", calls.Load())
	}
}

func TestCacheTargetChangedDuringUpdate(t *testing.T) {
	s, src := storeFor(t), sampleSource()
	path := filepath.Join(s.dir, src.SHA256+".json")
	s.client.Transport = transport(func(*http.Request) (*http.Response, error) {
		if err := os.Mkdir(path, 0700); err != nil {
			t.Fatal(err)
		}
		return reply(sample), nil
	})
	if err := s.update(t.Context(), src); err != ErrCache {
		t.Fatalf("replaced a directory: %v", err)
	}
	files, err := os.ReadDir(s.dir)
	if err != nil || len(files) != 1 || !files[0].IsDir() {
		t.Fatalf("unexpected cache files after failure %v %v", files, err)
	}
}

func TestCacheRejectsLinks(t *testing.T) {
	if runtime.GOOS == "windows" {
		t.Skip("creating symlinks requires a Windows privilege")
	}
	s, src := storeFor(t), sampleSource()
	external := filepath.Join(t.TempDir(), "external")
	if err := os.WriteFile(external, []byte(sample), 0600); err != nil {
		t.Fatal(err)
	}
	path := filepath.Join(s.dir, src.SHA256+".json")
	if err := os.Symlink(external, path); err != nil {
		t.Fatal(err)
	}
	if err := s.update(t.Context(), src); err != ErrCache {
		t.Fatalf("followed a file symlink: %v", err)
	}
	if err := os.Remove(path); err != nil {
		t.Fatal(err)
	}
	if err := os.Link(external, path); err != nil {
		t.Fatal(err)
	}
	if _, err := s.load(t.Context(), src); err != ErrCache {
		t.Fatalf("read a hard link: %v", err)
	}
	link := filepath.Join(t.TempDir(), "link")
	if err := os.Symlink(s.dir, link); err != nil {
		t.Fatal(err)
	}
	if _, err := New(link); err != ErrCache {
		t.Fatalf("followed a directory symlink: %v", err)
	}
}

func TestTransportPolicy(t *testing.T) {
	tr := downloadClient().Transport.(*http.Transport)
	if tr.Proxy != nil || !tr.DisableCompression || tr.TLSClientConfig.InsecureSkipVerify {
		t.Fatal("unsafe download policy")
	}
	for _, addr := range []string{"127.0.0.1:443", "[::1]:443", "[::ffff:10.0.0.1]:443", "169.254.1.1:443", "8.8.8.8:80", "host:443", "[fc00::1]:443"} {
		if checkPeer(t.Context(), "tcp", addr, nil) != ErrDownload {
			t.Errorf("accepted %q", addr)
		}
	}
	if err := checkPeer(t.Context(), "tcp", "8.8.8.8:443", nil); err != nil {
		t.Fatal(err)
	}
}

func TestUpdateCancellationTakesPrecedenceOverHTTPStatus(t *testing.T) {
	s, src := storeFor(t), sampleSource()
	ctx, cancel := context.WithCancel(t.Context())
	defer cancel()
	s.client.Transport = transport(func(*http.Request) (*http.Response, error) {
		cancel()
		res := reply("upstream diagnostic")
		res.StatusCode = http.StatusServiceUnavailable
		return res, nil
	})
	if err := s.update(ctx, src); err != context.Canceled {
		t.Fatalf("cancelled response: %v", err)
	}
	if _, err := s.load(t.Context(), src); err != ErrNotInstalled {
		t.Fatal("cancelled response installed")
	}
}

func TestUpdateWithRetryHint(t *testing.T) {
	for _, test := range []struct {
		name         string
		status       int
		transportErr error
		retry        bool
		want         error
	}{
		{"unavailable", 503, nil, true, ErrDownload},
		{"timeout", 0, context.DeadlineExceeded, true, ErrDownload},
		{"interrupted", 0, io.ErrUnexpectedEOF, true, ErrDownload},
		{"blocked peer", 0, ErrDownload, false, ErrDownload},
		{"unknown transport failure", 0, errors.New("private upstream details"), false, ErrDownload},
		{"redirect", 302, nil, false, ErrDownload},
		{"not found", 404, nil, false, ErrDownload},
		{"wrong content", 200, nil, false, ErrIntegrity},
	} {
		t.Run(test.name, func(t *testing.T) {
			s := storeFor(t)
			calls := 0
			s.client.Transport = transport(func(*http.Request) (*http.Response, error) {
				calls++
				if test.transportErr != nil {
					return nil, test.transportErr
				}
				r := reply(sample)
				r.StatusCode = test.status
				if test.status == 302 {
					r.Header.Set("Location", "https://other.invalid/private")
				}
				return r, nil
			})
			const id = "geosite:epicgames"
			retry, err := s.UpdateWithRetryHint(t.Context(), id)
			if err != test.want || retry != test.retry || calls != 1 {
				t.Fatalf("retry %v, error %v, calls %d", retry, err, calls)
			}
			if err := s.Update(t.Context(), id); err != test.want || calls != 2 {
				t.Fatalf("legacy update: %v, calls %d", err, calls)
			}
		})
	}
}

func TestConcurrentRepairPreservesPublishedFile(t *testing.T) {
	s, next, old := migration(t)
	path := filepath.Join(s.dir, next.SHA256+".json")
	if err := os.WriteFile(path, []byte(nextBody[:10]), 0600); err != nil {
		t.Fatal(err)
	}
	var opened os.FileInfo
	s.client.Transport = transport(func(req *http.Request) (*http.Response, error) {
		// Model another process finishing the repair during our download.
		// Its reader has opened the file but hasn't checked its identity yet.
		if err := s.publish(req.Context(), next, []byte(nextBody)); err != nil {
			t.Fatal(err)
		}
		reader, err := openCacheFile(path)
		if err != nil {
			t.Fatal(err)
		}
		t.Cleanup(func() { reader.Close() })
		opened, err = reader.Stat()
		if err != nil {
			t.Fatal(err)
		}
		return reply(nextBody), nil
	})
	if err := s.update(t.Context(), next); err != nil {
		t.Fatal(err)
	}
	final, err := os.Lstat(path)
	if err != nil || opened == nil || !os.SameFile(opened, final) {
		t.Fatal("duplicate repair invalidated an in-flight cache read")
	}
	for _, src := range []source{next, old} {
		if _, err := s.load(t.Context(), src); err != nil {
			t.Fatal(err)
		}
	}
}
