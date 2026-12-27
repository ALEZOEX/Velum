package main

import (
	"encoding/json"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"velum/daemon/geodata"
)

func TestGeoAPIIsAuthenticatedAndPathFree(t *testing.T) {
	dir := filepath.Join(t.TempDir(), "geo")
	s := service{geoDir: dir, token: "fixture"}
	for _, c := range []struct {
		method, body string
		auth         bool
		want         int
	}{
		{"GET", "", false, 401},
		{"POST", `{"id":"geosite:steam"}`, false, 401},
		{"POST", `{"id":"file:///tmp/other"}`, true, 400},
		{"POST", `{"id":"geoip:../../etc"}`, true, 400},
		{"POST", `{"id":"geosite:steam","url":"https://invalid.test"}`, true, 400},
		{"POST", `{}`, true, 400},
		{"DELETE", "", true, 405},
		{"GET", "", true, 200},
	} {
		r := httptest.NewRequest(c.method, "/v1/geodata", strings.NewReader(c.body))
		if c.auth {
			r.Header.Set("Authorization", "Bearer fixture")
		}
		w := httptest.NewRecorder()
		s.handler(w, r)
		if w.Code != c.want || w.Header().Get("Cache-Control") != "no-store" || strings.Contains(w.Body.String(), dir) {
			t.Fatalf("%v: %d %q", c, w.Code, w.Body.String())
		}
		if c.want == 200 {
			var result struct {
				Entries []struct {
					geodata.Entry
					Installed bool
				} `json:"entries"`
			}
			if err := json.Unmarshal(w.Body.Bytes(), &result); err != nil || len(result.Entries) != len(geodata.Catalog()) {
				t.Fatal(err)
			}
			for i, item := range result.Entries {
				if item.Installed || item.Entry != geodata.Catalog()[i] {
					t.Fatalf("unverified entry %+v", item)
				}
			}
		} else if _, err := os.Stat(dir); !os.IsNotExist(err) {
			t.Fatal("invalid request reached cache")
		}
	}
}

func TestGeoAPIRevision(t *testing.T) {
	s := service{geoDir: filepath.Join(t.TempDir(), "geo"), token: "fixture"}
	const rev = geodata.ReviewedVersion
	for _, tc := range []struct {
		method, query, body string
		status              int
	}{
		{"GET", "?revision=" + rev, "", 200},
		{"GET", "?revision=latest", "", 400},
		{"GET", "?revision=" + rev + "&revision=", "", 400},
		{"GET", "?Revision=" + rev, "", 400},
		{"GET", "?revision=%xx", "", 400},
		{"POST", "", `{"id":"geoip:ru","revision":null}`, 400},
		{"POST", "", `{"id":"geoip:ru","revision":"bad","revision":""}`, 400},
		{"POST", "", `{"id":"geoip:ru","revision":"bad"}`, 400},
		{"POST", "?revision=" + rev, `{"id":"geoip:ru"}`, 400},
	} {
		r := httptest.NewRequest(tc.method, "/v1/geodata"+tc.query, strings.NewReader(tc.body))
		r.Header.Set("Authorization", "Bearer fixture")
		w := httptest.NewRecorder()
		s.handler(w, r)
		if w.Code != tc.status {
			t.Fatalf("%+v: %d", tc, w.Code)
		}
		if tc.status == 200 {
			var result struct{ Entries []geodata.Entry }
			if err := json.Unmarshal(w.Body.Bytes(), &result); err != nil || len(result.Entries) != len(geodata.Catalog()) {
				t.Fatal("missing catalog", err)
			}
			for _, entry := range result.Entries {
				if entry.Version != rev {
					t.Fatalf("mixed version %s", entry.ID)
				}
			}
		}
	}
}

func TestConnectGeoRevision(t *testing.T) {
	for _, rev := range []string{"", geodata.Version, geodata.ReviewedVersion, "latest"} {
		var req ConnectRequest
		body := `{"settings":{"routeMode":"rules","geoRevision":"` + rev + `"}}`
		r := httptest.NewRequest("POST", "/v1/connect", strings.NewReader(body))
		if err := decodeBody(httptest.NewRecorder(), r, &req); err != nil || req.Settings.GeoRevision != rev {
			t.Fatal("settings lost", err)
		}
		if (req.Settings.Validate(true) == nil) != (rev != "latest") {
			t.Fatal("bad validation", rev)
		}
	}
}

func TestConnectRejectsAmbiguousGeoSelection(t *testing.T) {
	const direct = `"routeMode":"rules","rules":[{"type":"geosite","value":"category-ads","action":"direct"}]`
	const reviewed = `"geoRevision":"` + geodata.ReviewedVersion + `"`
	for _, tc := range []struct{ name, fields string }{
		{"null", `"geoRevision":null`},
		{"duplicate", reviewed + `,"geoRevision":""`},
		{"escaped duplicate", reviewed + `,"geo\u0052evision":""`},
		{"case alias", reviewed + `,"GeoRevision":""`},
		{"merged settings", reviewed + `},"settings":{"geoRevision":""`},
		{"unknown field", reviewed + `,"path":"local"`},
	} {
		t.Run(tc.name, func(t *testing.T) {
			body := `{"settings":{` + direct + "," + tc.fields + `}}`
			r := httptest.NewRequest("POST", "/v1/connect", strings.NewReader(body))
			var req ConnectRequest
			if decodeBody(httptest.NewRecorder(), r, &req) == nil && req.Settings.Validate(true) == nil {
				t.Fatalf("accepted ambiguous direct route with revision %q", req.Settings.GeoRevision)
			}
		})
	}
}
