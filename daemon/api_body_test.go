package main

import (
	"bytes"
	"encoding/json"
	"fmt"
	"net/http/httptest"
	"slices"
	"strings"
	"testing"

	"velum/daemon/profile"
)

func TestDecodeBodyFullRouteProfile(t *testing.T) {
	req := ConnectRequest{URI: "trojan://test@192.0.2.1:443?sni=example.com&type=tcp"}
	req.Settings.RouteMode = "rules"
	suffix := strings.Repeat(strings.Repeat("a", 58)+".", 4) + "example.org"
	for i := range 500 {
		domain := fmt.Sprintf("%03d.%s", i, suffix)
		req.Settings.Rules = append(req.Settings.Rules, RouteRule{Action: "direct", Type: "domain", Value: domain})
	}
	if err := req.Settings.Validate(false); err != nil {
		t.Fatal(err)
	}
	if _, err := profile.BuildConfig(req.URI, false, "", req.Settings); err != nil {
		t.Fatal(err)
	}
	body, err := json.Marshal(req)
	if err != nil {
		t.Fatal(err)
	}
	r := httptest.NewRequest("POST", "/v1/connect", bytes.NewReader(body))
	var got ConnectRequest
	if err := decodeBody(httptest.NewRecorder(), r, &got); err != nil {
		t.Fatalf("valid %d-byte profile: %v", len(body), err)
	}
	if got.URI != req.URI || !slices.Equal(got.Settings.Rules, req.Settings.Rules) {
		t.Fatal("profile changed during decoding")
	}
}

func TestDecodeBodyLimits(t *testing.T) {
	for _, tc := range []struct {
		path   string
		target any
		limit  int
	}{
		{"/v1/connect", &ConnectRequest{}, (128 << 10) + (1 << 20)},
		{"/v1/probe", &struct{ URI string }{}, 128 << 10},
	} {
		body := "{}" + strings.Repeat(" ", tc.limit-2)
		for _, payload := range []string{body, body + " ", "{}{}"} {
			r := httptest.NewRequest("POST", tc.path, strings.NewReader(payload))
			r.ContentLength = -1
			err := decodeBody(httptest.NewRecorder(), r, tc.target)
			if (err == nil) != (payload == body) {
				t.Errorf("%s unexpected result for %d bytes: %v", tc.path, len(payload), err)
			}
		}
	}
}

func TestRuleDigestScopeAndEncoding(t *testing.T) {
	// Exercise the encoder independently of provider validation.
	req := ConnectRequest{ProfileSource: "ab01ab01ab01ab01", Settings: ConnectionSettings{
		RouteMode: "rules", GeoRevision: "rev", Rules: []RouteRule{{Action: "proxy", Type: "domain", Value: "<a>&b"}},
	}}
	if got := req.ruleDigest(); got != "cdbcd3997de0c77a4e206266b44b1a4a32544b4bc00e3ad53e1e634520e697af" {
		t.Fatalf("unexpected encoding or revision: %s", got)
	}
	for _, tc := range []struct {
		name       string
		source     profileSource
		mode       string
		exclusions []string
	}{
		{"legacy", "", "rules", nil},
		{"local", "local", "rules", nil},
		{"global", req.ProfileSource, "global", nil},
		{"exclusions", req.ProfileSource, "rules", []string{"example.org"}},
	} {
		t.Run(tc.name, func(t *testing.T) {
			candidate := req
			candidate.ProfileSource, candidate.Settings.RouteMode, candidate.Exclusions = tc.source, tc.mode, tc.exclusions
			if got := candidate.ruleDigest(); got != "" {
				t.Fatalf("unexpected rule digest %q", got)
			}
		})
	}
}
