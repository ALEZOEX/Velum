//go:build geo_review

package main

import (
	"bytes"
	"encoding/json"
	"io"
	"net/http/httptest"
	"os"
	"path/filepath"
	"slices"
	"testing"

	"velum/daemon/geodata"
	"velum/daemon/profile"
)

// Same authenticated HTTP handlers as the desktop client, with no listener.
// Import only from local snapshots. No cache miss should trigger a download.
func TestGeoRevisionSelection(t *testing.T) {
	root, err := os.OpenRoot(os.Getenv("VELUM_GEO_SNAPSHOTS"))
	if err != nil {
		t.Fatal(err)
	}
	defer root.Close()
	s := service{token: "fixture", geoDir: filepath.Join(t.TempDir(), "cache")}
	const rev = geodata.ReviewedVersion
	type item struct {
		geodata.Entry
		Installed                         bool
		InstalledVersion, InstalledSHA256 string
	}
	post := func(name, version, revision string, status int) item {
		t.Helper()
		f, err := root.Open(filepath.Join(version, "geo", "geosite", name+".json"))
		if err != nil {
			t.Fatal(err)
		}
		defer f.Close()
		raw, err := io.ReadAll(io.LimitReader(f, geodata.MaxSize+1))
		if err != nil {
			t.Fatal(err)
		}
		body := map[string]any{"id": "geosite:" + name, "data": raw}
		if revision != "" {
			body["revision"] = revision
		}
		data, err := json.Marshal(body)
		if err != nil {
			t.Fatal(err)
		}
		r := httptest.NewRequest("POST", "/v1/geodata/import", bytes.NewReader(data))
		r.Header.Set("Authorization", "Bearer fixture")
		w := httptest.NewRecorder()
		s.handler(w, r)
		if w.Code != status {
			t.Fatalf("import %s: %d", name, w.Code)
		}
		if status != 200 {
			return item{}
		}
		var result struct{ Entries []item }
		if err := json.Unmarshal(w.Body.Bytes(), &result); err != nil {
			t.Fatal(err)
		}
		for _, row := range result.Entries {
			if row.ID == body["id"] {
				if !row.Installed || row.Version != version || row.InstalledVersion != version || row.InstalledSHA256 != row.SHA256 {
					t.Fatalf("bad inventory: %+v", row)
				}
				return row
			}
		}
		t.Fatal("missing installed file")
		return item{}
	}
	const ads = "category-ads"
	settings := profile.ConnectionSettings{RouteMode: "rules", Rules: []profile.RouteRule{{Type: "geosite", Value: ads, Action: "block"}}}
	post(ads, geodata.Version, "", 200)
	settings.GeoRevision = rev
	if err := settings.LoadGeo(t.Context(), s.geoDir); err == nil {
		t.Fatal("fell back to standard revision")
	}
	post(ads, geodata.Version, rev, 502)
	selected := post(ads, rev, rev, 200)
	post(ads, geodata.Version, rev, 502)
	post(ads, rev, "", 502)
	check := func(revision string, old bool) {
		t.Helper()
		settings.GeoRevision = revision
		if err := settings.LoadGeo(t.Context(), s.geoDir); err != nil {
			t.Fatal(err)
		}
		cfg, err := profile.BuildConfigWithOutbound(map[string]any{"tag": "proxy"}, false, "", settings)
		if err != nil {
			t.Fatal(err)
		}
		rules := cfg["route"].(map[string]any)["rule_set"].([]any)[0].(map[string]any)["rules"].([]geodata.Set)[0]
		if slices.Contains(rules.DomainSuffix, "51.la") != old || slices.Contains(rules.DomainSuffix, "doubleclick.ne.jp") == old {
			t.Fatal("incorrect effective routing snapshot")
		}
	}
	check(rev, false)
	check("", true)
	if err := os.WriteFile(filepath.Join(s.geoDir, selected.SHA256+".json"), []byte("{}"), 0600); err != nil {
		t.Fatal(err)
	}
	settings.GeoRevision = rev
	if err := settings.LoadGeo(t.Context(), s.geoDir); err == nil {
		t.Fatal("corrupt selected file did not block connection")
	}
	check("", true)
	// Identical source bytes must still report the requested revision.
	old := post("telegram", geodata.Version, "", 200)
	shared := post("telegram", rev, rev, 200)
	if old.SHA256 != shared.SHA256 {
		t.Fatal("expected a shared file")
	}
}
