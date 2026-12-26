package geodata

import (
	"bytes"
	"context"
	"net/http"
	"os"
	"path/filepath"
	"runtime"
	"testing"
	"time"
)

func TestImportRejectsBeforeCacheAccess(t *testing.T) {
	dir := filepath.Join(t.TempDir(), "cache")
	src := catalog[0]
	for _, test := range []struct {
		id   string
		data []byte
		want error
	}{
		{"", []byte(sample), ErrUnknown},
		{"../example.json", []byte(sample), ErrUnknown},
		{src.ID, nil, ErrIntegrity},
		{src.ID, make([]byte, src.Size-1), ErrIntegrity},
		{src.ID, make([]byte, src.Size), ErrIntegrity},
		{src.ID, make([]byte, MaxSize+1), ErrIntegrity},
	} {
		if data, err := Import(t.Context(), dir, test.id, test.data); err != test.want || data != nil {
			t.Fatalf("id=%q size=%d: %v", test.id, len(test.data), err)
		}
	}
	updateSlot <- struct{}{}
	defer func() { <-updateSlot }()
	ctx, cancel := context.WithTimeout(t.Context(), 100*time.Millisecond)
	defer cancel()
	if _, err := Import(ctx, dir, src.ID, []byte(sample)); err != context.DeadlineExceeded {
		t.Fatalf("bypassed update queue: %v", err)
	}
	if _, err := os.Lstat(dir); !os.IsNotExist(err) {
		t.Fatalf("unexpected cache: %v", err)
	}
}

func TestImportOfflineUpgradeAndRepair(t *testing.T) {
	s, target, old := migration(t)
	s.client.Transport = transport(func(*http.Request) (*http.Response, error) {
		t.Error("offline install attempted a download")
		return nil, ErrDownload
	})
	prior := localItem(t, s, target, old)
	if _, err := verifyFile(target, []byte(sample)); err != ErrIntegrity {
		t.Fatalf("accepted prior revision: %v", err)
	}
	invalid := target
	invalid.Count++
	if _, err := verifyFile(invalid, []byte(nextBody)); err != ErrInvalid {
		t.Fatalf("skipped schema checks: %v", err)
	}
	raw := []byte(nextBody)
	file, err := verifyFile(target, raw)
	if err != nil {
		t.Fatal(err)
	}
	raw[0] ^= 1
	install := func(ctx context.Context) ([]byte, error) {
		return s.manageFile(ctx, target.ID, []source{target}, history{target.ID: {old}}, file)
	}
	installSlot <- struct{}{}
	ctx, cancel := context.WithTimeout(t.Context(), 100*time.Millisecond)
	defer cancel()
	data, err := install(ctx)
	<-installSlot
	if err != context.DeadlineExceeded || data != nil || localItem(t, s, target, old) != prior {
		t.Fatalf("cancelled upgrade affected predecessor: %v", err)
	}

	path := filepath.Join(s.dir, target.SHA256+".json")
	if runtime.GOOS != "windows" {
		if err := os.WriteFile(path, raw, 0600); err != nil {
			t.Fatal(err)
		}
		if err := os.Chmod(path, 0644); err != nil {
			t.Fatal(err)
		}
		if data, err := install(t.Context()); err != ErrCache || data != nil {
			t.Fatalf("replaced unsafe file: %v", err)
		}
		if err := os.Remove(path); err != nil {
			t.Fatal(err)
		}
	}
	for _, damage := range [][]byte{nil, raw, []byte("truncated")} {
		if damage != nil {
			if err := os.WriteFile(path, damage, 0600); err != nil {
				t.Fatal(err)
			}
		}
		data, err := install(t.Context())
		if err != nil || report(t, data) != installedItem(target.Entry, target.Entry) {
			t.Fatalf("offline install or repair: %v", err)
		}
		got, err := readPrivate(path, target.Size)
		if err != nil || string(got) != nextBody {
			t.Fatalf("incorrect published bytes or permissions: %v", err)
		}
	}
	if _, err := s.load(t.Context(), old); err != nil {
		t.Fatalf("lost previous verified file: %v", err)
	}
	obsolete, err := verifyFile(old, []byte(sample))
	if err != nil {
		t.Fatal(err)
	}
	if _, err := s.install(t.Context(), target, obsolete); err != ErrIntegrity {
		t.Fatalf("accepted obsolete revision on cache hit: %v", err)
	}
	got, err := os.ReadFile(path)
	if err != nil || !bytes.Equal(got, []byte(nextBody)) {
		t.Fatal("rollback changed current bytes")
	}
}
