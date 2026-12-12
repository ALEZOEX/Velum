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
