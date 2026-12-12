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
)

// Store caches verified source bytes, keyed only by catalog digest. Share one
// Store per private directory. No background work or persistent handles.
type Store struct {
	dir     string
	base    os.FileInfo
	client  *http.Client
	updates chan struct{}
}

// API requests and connection preparation can open separate Store handles.
// Hold this only during local I/O. Windows may refuse to replace open files.
var cacheFiles sync.RWMutex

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
	return &Store{dir: dir, base: base, client: downloadClient(), updates: make(chan struct{}, 1)}, nil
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

// Load never downloads. An explicitly approved predecessor remains usable
// while a new pin is absent, including during a failed or cancelled upgrade.
func (s *Store) Load(ctx context.Context, id string) (Set, error) {
	src, ok := lookup(id)
	if !ok {
		return Set{}, ErrUnknown
	}
	set, _, err := s.active(ctx, src, previousCatalog[id])
	return set, err
}

func (s *Store) active(ctx context.Context, current, previous source) (Set, Entry, error) {
	set, err := s.load(ctx, current)
	// A present but corrupt or unsafe current file must not cause a downgrade.
	if err == ErrNotInstalled && previous.ID == current.ID &&
		previous.Version != current.Version && previous.SHA256 != current.SHA256 {
		current = previous
		set, err = s.load(ctx, current)
	}
	if err != nil {
		return Set{}, Entry{}, err
	}
	return set, current.Entry, nil
}

func (s *Store) load(ctx context.Context, src source) (Set, error) {
	if err := ctx.Err(); err != nil {
		return Set{}, err
	}
	if s == nil {
		return Set{}, ErrCache
	}
	data, err := s.read(src)
	if err != nil {
		return Set{}, err
	}
	set, err := src.parse(data)
	if ctx.Err() != nil {
		return Set{}, ctx.Err()
	}
	return set, err
}

func (s *Store) read(src source) ([]byte, error) {
	cacheFiles.RLock()
	defer cacheFiles.RUnlock()
	if !s.safeDir() {
		return nil, ErrCache
	}
	return readPrivate(filepath.Join(s.dir, src.SHA256+".json"), src.Size)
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
	src, ok := lookup(id)
	if !ok {
		return ErrUnknown
	}
	return s.update(ctx, src)
}

func (s *Store) update(ctx context.Context, src source) error {
	if s == nil || s.updates == nil {
		return ErrCache
	}
	select {
	case s.updates <- struct{}{}:
		defer func() { <-s.updates }()
	case <-ctx.Done():
		return ctx.Err()
	}
	_, err := s.load(ctx, src)
	if err != ErrNotInstalled && err != ErrIntegrity {
		return err
	}
	data, err := s.fetch(ctx, src)
	if err != nil {
		return err
	}
	if _, err := src.parse(data); err != nil {
		return err
	}
	return s.publish(ctx, src, data)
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
	target, err := os.Lstat(path)
	if !errors.Is(err, os.ErrNotExist) && (err != nil || !target.Mode().IsRegular() || !private(target)) {
		return ErrCache
	}
	if err = ctx.Err(); err != nil {
		return err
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
		return nil, ErrDownload
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK || resp.Header.Get("Content-Encoding") != "" {
		return nil, ErrDownload
	}
	if resp.ContentLength >= 0 && resp.ContentLength != int64(src.Size) {
		return nil, ErrIntegrity
	}
	data, err := io.ReadAll(io.LimitReader(resp.Body, int64(src.Size)+1))
	if ctx.Err() != nil {
		return nil, ctx.Err()
	}
	if err != nil {
		return nil, ErrDownload
	}
	return data, nil
}
