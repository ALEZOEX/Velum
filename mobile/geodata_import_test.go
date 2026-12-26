package main

import (
	"bytes"
	"encoding/base64"
	"errors"
	"testing"

	"velum/daemon/geodata"
)

func TestImportGeodataRejectsNonFileRequests(t *testing.T) {
	base := t.TempDir()
	for _, body := range [][]byte{
		[]byte(`{}`), []byte(`{"id":"geoip:ru"}`),
		[]byte(`{"id":"geoip:ru","path":"local.json"}`),
		[]byte(`{"id":"geoip:ru","url":"https://example.invalid"}`),
		bytes.Repeat([]byte(" "), geodata.MaxImportRequest+1),
	} {
		if got, err := importGeodata(t.Context(), base, body); got != nil || !errors.Is(err, geodata.ErrInvalid) {
			t.Fatalf("unexpected result for %d-byte request: %v", len(body), err)
		}
	}
}

func TestImportGeodataIsSeparateFromOnlineUpdate(t *testing.T) {
	entry, ok := geodata.Lookup("geoip:ru")
	if !ok {
		t.Fatal("missing test pin")
	}
	// A full-size but corrupt file must reach verification, despite being
	// much larger than the existing online request limit.
	encoded := base64.StdEncoding.EncodeToString(make([]byte, entry.Size))
	body := []byte(`{"id":"geoip:ru","data":"` + encoded + `"}`)
	if got, err := importGeodata(t.Context(), "relative", body); got != nil || !errors.Is(err, geodata.ErrInvalid) {
		t.Fatal("accepted relative directory")
	}
	base := t.TempDir()
	if got := geodataResponse(importGeodata(t.Context(), base, body)); got != `{"error":"integrity"}` {
		t.Fatalf("unexpected offline result: %q", got)
	}
	if got := geodataResponse(manageGeodata(t.Context(), base, body)); got != `{"error":"invalid"}` {
		t.Fatalf("unexpected online result: %q", got)
	}
}
