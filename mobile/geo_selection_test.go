package main

import (
	"testing"

	"velum/daemon/geodata"
)

func TestMobileGeoSelection(t *testing.T) {
	const reviewed = `,"geoRevision":"` + geodata.ReviewedVersion + `"`
	for _, tc := range []struct {
		name, fields string
		valid        bool
		want         string
	}{
		{"legacy", "", true, ""},
		{"selected", reviewed, true, geodata.ReviewedVersion},
		{"null", `,"geoRevision":null`, false, ""},
		{"duplicate", reviewed + `,"geoRevision":""`, false, ""},
		{"alias", `,"GeoRevision":""`, false, ""},
		{"merged settings", reviewed + `},"settings":{"geoRevision":""`, false, ""},
	} {
		t.Run(tc.name, func(t *testing.T) {
			body := `{"uri":"socks5://example.org:1080","profileSource":"fixture","settings":{"mode":"tun","routeMode":"rules","rules":[{"type":"geosite","value":"category-ads","action":"direct"}]` + tc.fields + `}}`
			req, err := parseRequest([]byte(body))
			if (err == nil) != tc.valid || req.Settings.GeoRevision != tc.want {
				t.Fatalf("revision %q, err %v", req.Settings.GeoRevision, err)
			}
		})
	}
}
