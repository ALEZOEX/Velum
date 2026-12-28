package geodata

import (
	"bytes"
	"context"
	"crypto/tls"
	"errors"
	"io"
	"net"
	"net/http"
	"net/netip"
	"os"
	"path/filepath"
	"sync"
	"syscall"
	"time"
)

// Avoid returning local paths, upstream URLs or response bodies over an API.
var (
	ErrCache        = errors.New("geodata cache unavailable or unsafe")
	ErrNotInstalled = errors.New("geodata not installed")
	ErrDownload     = errors.New("geodata download failed")
	errTransient    = errors.New("temporary download failure")
)

// Store caches verified source bytes, keyed only by catalog digest.
// No background work or persistent handles.
type Store struct {
	dir    string
	base   os.FileInfo
	client *http.Client
}

// API requests and connection preparation can open separate Store handles.
// Hold this only during local I/O. Windows may refuse to replace open files.
var cacheFiles sync.RWMutex

// Manage gates whole inventory requests, but Store.Update can also be called
// directly. Serialize the cache check through publication across all handles.
var installSlot = make(chan struct{}, 1)

// New opens an absolute, private directory, creating only the last component.
// The caller owns the trusted parent path and its access policy, including
// inherited Windows ACLs. Never take this directory from an API request.
func New(dir string) (*Store, error) {
	if !filepath.IsAbs(dir) || dir != filepath.Clean(dir) {
		return nil, ErrCache
	}
	if err := os.Mkdir(dir, 0700); err != nil && !errors.Is(err, os.ErrExist) {
		return nil, ErrCache
	}
	base, err := os.Lstat(dir)
	if err != nil || !base.IsDir() || !private(base) {
		return nil, ErrCache
	}
	store := &Store{dir: dir, base: base, client: downloadClient()}
	// Windows Lstat may defer resolving the directory ID until SameFile.
	// Resolve it now so a replacement before the first read is detected.
	if !store.safeDir() {
		return nil, ErrCache
	}
	return store, nil
}

func (s *Store) safeDir() bool {
	if s == nil || s.base == nil {
		return false
	}
	info, err := os.Lstat(s.dir)
	return err == nil && info.IsDir() && private(info) && os.SameFile(info, s.base)
}

// Installed verifies the entire cached file, including its type and digest.
func (s *Store) Installed(ctx context.Context, id string) bool {
	_, err := s.Load(ctx, id)
	return err == nil
}

// Load never downloads. If a target is missing, use the newest installed,
// explicitly approved revision. Never skip a corrupt or unsafe file.
func (s *Store) Load(ctx context.Context, id string) (Set, error) {
	return s.LoadRevision(ctx, id, "")
}

// LoadRevision loads one dataset from the explicitly requested snapshot.
// Missing or invalid data never causes a switch to another catalog.
func (s *Store) LoadRevision(ctx context.Context, id, revision string) (Set, error) {
	targets, previous := revisionCatalog(revision)
	src, ok := findSource(targets, id)
	if !ok {
		return Set{}, ErrUnknown
	}
	set, _, err := s.active(ctx, src, previous[id]...)
	return set, err
}

func (s *Store) active(ctx context.Context, current source, previous ...source) (Set, Entry, error) {
	if err := ctx.Err(); err != nil {
		return Set{}, Entry{}, err
	}
	src, data, err := s.read(ctx, current, previous)
	if ctx.Err() != nil {
		return Set{}, Entry{}, ctx.Err()
	}
	if err != nil {
		return Set{}, Entry{}, err
	}
	set, err := src.parse(data)
	if ctx.Err() != nil {
		return Set{}, Entry{}, ctx.Err()
	}
	if err != nil {
		return Set{}, Entry{}, err
	}
	return set, src.Entry, nil
}

// An update checks only the exact target. A usable predecessor must never
// suppress the requested upgrade.
func (s *Store) load(ctx context.Context, src source) (Set, error) {
	set, _, err := s.active(ctx, src)
	return set, err
}

// Select and read one file under a single lock, so publication cannot split
// the lookup across revisions. Parsing the private copy needs no lock.
func (s *Store) read(ctx context.Context, current source, previous []source) (source, []byte, error) {
	cacheFiles.RLock()
	defer cacheFiles.RUnlock()
	if !s.safeDir() {
		return source{}, nil, ErrCache
	}
	candidate := current
	for {
		if err := ctx.Err(); err != nil {
			return source{}, nil, err
		}
		if !candidate.validPin() {
			return source{}, nil, ErrInvalid
		}
		data, err := readPrivate(filepath.Join(s.dir, candidate.SHA256+".json"), candidate.Size)
		if err != ErrNotInstalled || len(previous) == 0 {
			return candidate, data, err
		}
		candidate, previous = previous[0], previous[1:]
		if candidate.ID != current.ID || candidate.Version == current.Version || candidate.SHA256 == current.SHA256 {
			return source{}, nil, ErrInvalid
		}
	}
}

func readPrivate(name string, size int) ([]byte, error) {
	before, err := os.Lstat(name)
	if errors.Is(err, os.ErrNotExist) {
		return nil, ErrNotInstalled
	}
	if err != nil || !before.Mode().IsRegular() || !private(before) {
		return nil, ErrCache
	}
	file, err := openCacheFile(name)
	if err != nil {
		return nil, ErrCache
	}
	defer file.Close()
	after, err := file.Stat()
	if err != nil || !os.SameFile(before, after) || !private(after) {
		return nil, ErrCache
	}
	if after.Size() != int64(size) {
		return nil, ErrIntegrity
	}
	data, err := io.ReadAll(io.LimitReader(file, int64(size)+1))
	if err != nil {
		return nil, ErrCache
	}
	final, err := os.Lstat(name)
	if err != nil || !os.SameFile(after, final) || !private(final) {
		return nil, ErrCache
	}
	return data, nil
}

// Update installs the pinned revision once. Concurrent installs can be
// cancelled while queued. A valid cached file never requires connectivity.
func (s *Store) Update(ctx context.Context, id string) error {
	_, err := s.UpdateWithRetryHint(ctx, id)
	return err
}

// UpdateWithRetryHint performs one Update and reports whether a temporary
// download failure warrants a retry. The caller owns the retry budget.
func (s *Store) UpdateWithRetryHint(ctx context.Context, id string) (bool, error) {
	src, ok := lookup(id)
	if !ok {
		return false, ErrUnknown
	}
	return s.updateWithRetryHint(ctx, src)
}

func (s *Store) update(ctx context.Context, src source) error {
	_, err := s.updateWithRetryHint(ctx, src)
	return err
}

func (s *Store) updateWithRetryHint(ctx context.Context, src source) (bool, error) {
	return s.install(ctx, src, nil)
}

func (s *Store) install(ctx context.Context, src source, file *verifiedFile) (bool, error) {
	if s == nil || s.base == nil {
		return false, ErrCache
	}
	select {
	case installSlot <- struct{}{}:
		defer func() { <-installSlot }()
	case <-ctx.Done():
		return false, ctx.Err()
	}
	if file != nil && file.target != src.Entry {
		return false, ErrIntegrity
	}
	_, err := s.load(ctx, src)
	if err != ErrNotInstalled && err != ErrIntegrity {
		return false, err
	}
	if file != nil {
		return false, s.publish(ctx, src, file.raw)
	}
	data, err := s.fetch(ctx, src)
	if err == errTransient {
		return true, ErrDownload
	}
	if err != nil {
		return false, err
	}
	if _, err := src.parse(data); err != nil {
		return false, err
	}
	return false, s.publish(ctx, src, data)
}

func (s *Store) publish(ctx context.Context, src source, data []byte) error {
	if err := ctx.Err(); err != nil {
		return err
	}
	if !s.safeDir() {
		return ErrCache
	}
	tmp, err := os.CreateTemp(s.dir, ".geodata-*")
	if err != nil {
		return ErrCache
	}
	defer os.Remove(tmp.Name())
	_, err = tmp.Write(data)
	if err == nil {
		err = tmp.Sync()
	}
	closeErr := tmp.Close()
	if err != nil || closeErr != nil {
		return ErrCache
	}

	cacheFiles.Lock()
	defer cacheFiles.Unlock()
	if err := ctx.Err(); err != nil {
		return err
	}
	if !s.safeDir() {
		return ErrCache
	}
	staged, err := readPrivate(tmp.Name(), src.Size)
	if err != nil || !bytes.Equal(staged, data) {
		return ErrCache
	}
	path := filepath.Join(s.dir, src.SHA256+".json")
	// Another process may have completed the install during our download.
	// Replacing identical bytes would invalidate its readers' SameFile checks.
	current, err := readPrivate(path, src.Size)
	if err != nil && err != ErrNotInstalled && err != ErrIntegrity {
		return ErrCache
	}
	if err := ctx.Err(); err != nil {
		return err
	}
	if err == nil && bytes.Equal(current, data) {
		return nil
	}
	// Same-directory replacement. Never unlink the old file first. Distinct
	// revisions coexist, so an unavailable upgrade cannot remove prior data.
	if err = os.Rename(tmp.Name(), path); err != nil {
		return ErrCache
	}
	return nil
}

func checkPeer(_ context.Context, _, address string, _ syscall.RawConn) error {
	peer, err := netip.ParseAddrPort(address)
	ip := peer.Addr().Unmap()
	if err != nil || peer.Port() != 443 || !ip.IsGlobalUnicast() || ip.IsPrivate() {
		return ErrDownload
	}
	return nil
}

func downloadClient() *http.Client {
	dialer := net.Dialer{
		Timeout:        10 * time.Second,
		ControlContext: checkPeer,
	}
	return &http.Client{
		Timeout:       30 * time.Second,
		CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse },
		// A dedicated transport does not pick up proxy settings, cookies
		// or credentials from the environment or the default HTTP client.
		Transport: &http.Transport{
			DialContext:            dialer.DialContext,
			TLSClientConfig:        &tls.Config{MinVersion: tls.VersionTLS12},
			DisableCompression:     true,
			DisableKeepAlives:      true,
			MaxResponseHeaderBytes: 32 << 10,
		},
	}
}

func downloadFailure(err error) error {
	var timeout net.Error
	if (errors.As(err, &timeout) && timeout.Timeout()) ||
		errors.Is(err, io.EOF) || errors.Is(err, io.ErrUnexpectedEOF) ||
		errors.Is(err, syscall.ECONNRESET) {
		return errTransient
	}
	return ErrDownload
}

func (s *Store) fetch(ctx context.Context, src source) ([]byte, error) {
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, src.url(), nil)
	if err != nil {
		return nil, ErrDownload
	}
	resp, err := s.client.Do(req)
	if err != nil {
		if ctx.Err() != nil {
			return nil, ctx.Err()
		}
		return nil, downloadFailure(err)
	}
	defer resp.Body.Close()
	if err := ctx.Err(); err != nil {
		return nil, err
	}
	switch resp.StatusCode {
	case http.StatusRequestTimeout, http.StatusInternalServerError, http.StatusBadGateway,
		http.StatusServiceUnavailable, http.StatusGatewayTimeout:
		return nil, errTransient
	case http.StatusOK:
	default:
		return nil, ErrDownload
	}
	if resp.Header.Get("Content-Encoding") != "" {
		return nil, ErrDownload
	}
	if resp.ContentLength >= 0 && resp.ContentLength != int64(src.Size) {
		return nil, ErrIntegrity
	}
	data, err := io.ReadAll(io.LimitReader(resp.Body, int64(src.Size)+1))
	if ctx.Err() != nil {
		return nil, ctx.Err()
	}
	// A reader can return excess bytes and a transport error together.
	if len(data) > src.Size {
		return nil, ErrIntegrity
	}
	if err != nil {
		return nil, downloadFailure(err)
	}
	return data, nil
}
