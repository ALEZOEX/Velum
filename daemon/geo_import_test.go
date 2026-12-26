package main

import (
	"context"
	"encoding/base64"
	"encoding/json"
	"errors"
	"io"
	"net/http/httptest"
	"net/http/httptrace"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"testing/iotest"

	"velum/daemon/geodata"
)

func TestGeoImportRejectsBeforeReading(t *testing.T) {
	s := service{token: "fixture"}
	for _, tc := range []struct {
		name, method, auth, allow string
		want                      int
	}{
		{"missing token", "POST", "", "", 401},
		{"wrong token", "POST", "Bearer other", "", 401},
		{"unauthenticated get", "GET", "", "", 401},
		{"get", "GET", "Bearer fixture", "POST", 405},
		{"put", "PUT", "Bearer fixture", "POST", 405},
	} {
		t.Run(tc.name, func(t *testing.T) {
			body := strings.NewReader("unread")
			r := httptest.NewRequest(tc.method, "/v1/geodata/import", body)
			if tc.auth != "" {
				r.Header.Set("Authorization", tc.auth)
			}
			w := httptest.NewRecorder()
			s.handler(w, r)
			if w.Code != tc.want || w.Header().Get("Allow") != tc.allow || int64(body.Len()) != body.Size() {
				t.Fatalf("status %d, Allow %q, remaining %d", w.Code, w.Header().Get("Allow"), body.Len())
			}
		})
	}
}

func TestGeoImportRejectsInvalidInputOffline(t *testing.T) {
	entry, ok := geodata.Lookup("geoip:ru")
	if !ok {
		t.Fatal("missing fixture catalog entry")
	}
	corrupt := base64.StdEncoding.EncodeToString(make([]byte, entry.Size))
	for _, tc := range []struct {
		name, body string
		want       int
	}{
		{"empty", "", 400},
		{"truncated", `{"id":"geoip:ru"`, 400},
		{"bad base64", `{"id":"geoip:ru","data":"private!!"}`, 400},
		{"unknown id", `{"id":"geoip:../private","data":"e30="}`, 400},
		{"url", `{"id":"geoip:ru","url":"http://127.0.0.1/private","data":"e30="}`, 400},
		{"extra object", `{"id":"geoip:ru","data":"e30="}{}`, 400},
		{"wrong length", `{"id":"geoip:ru","data":"e30="}`, 502},
		{"wrong digest", `{"id":"geoip:ru","data":"` + corrupt + `"}`, 502},
	} {
		t.Run(tc.name, func(t *testing.T) {
			s := service{token: "fixture", geoDir: filepath.Join(t.TempDir(), "cache")}
			ctx, cancel := context.WithCancel(t.Context())
			defer cancel()
			ctx = httptrace.WithClientTrace(ctx, &httptrace.ClientTrace{
				GetConn: func(string) {
					cancel()
					t.Error("offline import attempted an HTTP connection")
				},
			})
			r := httptest.NewRequestWithContext(ctx, "POST", "/v1/geodata/import", strings.NewReader(tc.body))
			r.Header.Set("Authorization", "Bearer fixture")
			w := httptest.NewRecorder()
			s.handler(w, r)
			var result map[string]string
			if w.Code != tc.want || w.Header().Get("Cache-Control") != "no-store" ||
				json.Unmarshal(w.Body.Bytes(), &result) != nil || len(result) != 1 || result["error"] == "" ||
				strings.Contains(result["error"], "private") || strings.Contains(result["error"], s.geoDir) ||
				strings.Contains(result["error"], "e30=") || strings.Contains(result["error"], "AAAA") {
				t.Fatalf("status %d, response %.200q", w.Code, w.Body.String())
			}
			if _, err := os.Stat(s.geoDir); !os.IsNotExist(err) {
				t.Fatal("invalid request reached the cache")
			}
		})
	}
}

func TestGeoImportBodyLimit(t *testing.T) {
	s := service{token: "fixture"}
	for _, tc := range []struct {
		name string
		body io.Reader
		want int
	}{
		{"read failure", iotest.ErrReader(errors.New("private read failure")), 400},
		{"at limit", strings.NewReader(strings.Repeat(" ", geodata.MaxImportRequest)), 400},
		{"over limit", strings.NewReader(strings.Repeat(" ", geodata.MaxImportRequest+1)), 413},
	} {
		t.Run(tc.name, func(t *testing.T) {
			r := httptest.NewRequest("POST", "/v1/geodata/import", tc.body)
			r.ContentLength = -1
			r.Header.Set("Authorization", "Bearer fixture")
			w := httptest.NewRecorder()
			s.handler(w, r)
			if w.Code != tc.want || strings.Contains(w.Body.String(), "private") {
				t.Fatalf("status %d, response %q", w.Code, w.Body.String())
			}
		})
	}
}

func TestGeoImportResult(t *testing.T) {
	const inventory = `{"entries":[]}`
	for _, tc := range []struct {
		name string
		err  error
		want int
	}{
		{"inventory", nil, 200},
		{"unsafe cache", geodata.ErrCache, 500},
		{"canceled", context.Canceled, 502},
		{"unexpected", errors.New("private information"), 502},
	} {
		t.Run(tc.name, func(t *testing.T) {
			w := httptest.NewRecorder()
			writeGeoResult(w, []byte(inventory), tc.err, "import failed")
			if w.Code != tc.want {
				t.Fatalf("status %d, want %d", w.Code, tc.want)
			}
			if tc.err == nil {
				if w.Body.String() != inventory {
					t.Fatalf("unexpected inventory %q", w.Body.String())
				}
				return
			}
			var result map[string]string
			if json.Unmarshal(w.Body.Bytes(), &result) != nil || len(result) != 1 ||
				result["error"] == "" || strings.Contains(result["error"], tc.err.Error()) {
				t.Fatalf("unexpected failure response %q", w.Body.String())
			}
		})
	}
}
