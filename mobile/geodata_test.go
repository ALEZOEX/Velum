package main

import (
	"context"
	"encoding/json"
	"errors"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"velum/daemon/geodata"
)

func TestManageGeodataList(t *testing.T) {
	base := t.TempDir()
	for _, body := range []string{"{}", `{"id":""}`} {
		raw, err := manageGeodata(t.Context(), base, []byte(body))
		if err != nil {
			t.Fatal(err)
		}
		var response struct {
			Entries []struct {
				geodata.Entry
				Installed *bool `json:"installed"`
			} `json:"entries"`
		}
		if err = json.Unmarshal(raw, &response); err != nil {
			t.Fatal(err)
		}
		catalog := geodata.Catalog()
		if len(response.Entries) != len(catalog) {
			t.Fatalf("expected %d metadata records", len(catalog))
		}
		for i, entry := range response.Entries {
			if entry.Entry != catalog[i] || entry.Installed == nil || *entry.Installed {
				t.Fatalf("wrong metadata for %s", entry.ID)
			}
		}
		if strings.Contains(string(raw), "https://") || strings.Contains(string(raw), base) {
			t.Fatal("exposed download URL or storage path")
		}
	}
	if files, err := os.ReadDir(filepath.Join(base, "geo")); err != nil || len(files) != 0 {
		t.Fatalf("list touched cached datasets: %v %v", files, err)
	}
}

func TestManageGeodataRejectsOtherInput(t *testing.T) {
	base := t.TempDir()
	for _, body := range []string{
		`{"id":"geosite:steam","url":"https://example.org"}`,
		`{"id":"geosite:steam","id":""}`,
		`{"id":"geosite:steam","path":"../other"}`,
		`{"id":null}`, `{"ID":""}`, `{"id":[]}`, `{"id":"../foo"}`, `{"id":"https://example.org"}`,
		`{"id":`, `[]`, `null`, `{}{}`, "{}" + strings.Repeat(" ", 255),
	} {
		if result, err := manageGeodata(t.Context(), base, []byte(body)); err == nil || result != nil {
			t.Errorf("accepted %q", body)
		}
	}
	if _, err := os.Stat(filepath.Join(base, "geo")); !errors.Is(err, os.ErrNotExist) {
		t.Fatal("processed invalid request")
	}
	ctx, cancel := context.WithCancel(t.Context())
	cancel()
	if _, err := manageGeodata(ctx, base, []byte(`{"id":"geosite:steam"}`)); !errors.Is(err, context.Canceled) {
		t.Fatalf("expected cancellation for known ID, got %v", err)
	}
}

func TestGeodataResponse(t *testing.T) {
	base := t.TempDir()
	if err := os.WriteFile(geoDir(base), []byte("private"), 0600); err != nil {
		t.Fatal(err)
	}
	if got := geodataResponse(manageGeodata(t.Context(), base, []byte(`{"id":"geosite:steam"}`))); got != `{"error":"cache"}` {
		t.Fatalf("unsafe cache response: %q", got)
	}
	for err, want := range map[error]string{
		nil:                      `{"entries":[]}`,
		geodata.ErrDownload:      `{"error":"download"}`,
		geodata.ErrInvalid:       `{"error":"invalid"}`,
		geodata.ErrIntegrity:     `{"error":"integrity"}`,
		context.DeadlineExceeded: `{"error":"timeout"}`,
		errors.New("private"):    `{"error":"unavailable"}`,
	} {
		if got := geodataResponse([]byte(`{"entries":[]}`), err); got != want {
			t.Errorf("got %q, want %q", got, want)
		}
	}
}

func TestManageGeodataRevision(t *testing.T) {
	base := t.TempDir()
	raw, err := manageGeodata(t.Context(), base, []byte(`{"revision":"`+geodata.ReviewedVersion+`"}`))
	var result struct{ Entries []geodata.Entry }
	if err != nil || json.Unmarshal(raw, &result) != nil || len(result.Entries) != len(geodata.Catalog()) {
		t.Fatal("missing catalog", err)
	}
	for _, entry := range result.Entries {
		if entry.Version != geodata.ReviewedVersion {
			t.Fatalf("wrong revision %s", entry.ID)
		}
	}
	for _, body := range []string{`{"revision":"bad"}`, `{"revision":null}`, `{"revision":"bad","revision":""}`, `{"id":"geoip:ru","revision":"latest"}`} {
		if raw, err := manageGeodata(t.Context(), base, []byte(body)); err == nil || raw != nil {
			t.Fatalf("accepted %s", body)
		}
	}
}
