package main

import (
	"fmt"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"golang.org/x/sys/unix"
)

func TestGeoImportNeverOpensCallerFile(t *testing.T) {
	dir := t.TempDir()
	path := filepath.Join(dir, "private.json")
	// Keep the raw path unambiguously invalid as padded base64.
	if len(path)%4 == 0 {
		path = filepath.Join(dir, "private2.json")
	}
	if err := os.WriteFile(path, []byte("{}"), 0600); err != nil {
		t.Fatal(err)
	}
	fd, err := unix.InotifyInit1(unix.IN_CLOEXEC | unix.IN_NONBLOCK)
	if err != nil {
		t.Fatal(err)
	}
	defer unix.Close(fd)
	if _, err := unix.InotifyAddWatch(fd, path, unix.IN_OPEN); err != nil {
		t.Fatal(err)
	}
	s := service{token: "fixture", geoDir: filepath.Join(dir, "cache")}
	for _, body := range []string{
		fmt.Sprintf(`{"id":"geoip:ru","path":%q}`, path),
		fmt.Sprintf(`{"id":"geoip:ru","data":%q}`, path),
		fmt.Sprintf(`{"id":%q,"data":"e30="}`, path),
	} {
		r := httptest.NewRequest("POST", "/v1/geodata/import", strings.NewReader(body))
		r.Header.Set("Authorization", "Bearer fixture")
		w := httptest.NewRecorder()
		s.handler(w, r)
		if w.Code != 400 || strings.Contains(w.Body.String(), path) {
			t.Fatalf("status %d, response %q", w.Code, w.Body.String())
		}
	}
	var buf [unix.SizeofInotifyEvent]byte
	if n, err := unix.Read(fd, buf[:]); err != unix.EAGAIN {
		t.Fatalf("expected no open events, read %d bytes, err %v", n, err)
	}
}
