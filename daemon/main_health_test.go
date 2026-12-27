package main

import (
	"encoding/json"
	"fmt"
	"net"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync/atomic"
	"testing"
	"time"
)

func proxyHealthRequest(s *service) *httptest.ResponseRecorder {
	r := httptest.NewRequest(http.MethodPost, "/v1/check?url=https://ignored.invalid", strings.NewReader(`{"url":"https://ignored.invalid"}`))
	r.Header.Set("Authorization", "Bearer "+s.token)
	w := httptest.NewRecorder()
	s.handler(w, r)
	return w
}

func TestProxyHealthOnlyPublishesMeasuredDelay(t *testing.T) {
	for _, tc := range []struct {
		name, body string
		code       int
		wantDelay  any
	}{
		{"missing", `{}`, 200, nil},
		{"trailing data", `{"delay":74}{"error":"failed"}`, 200, nil},
		{"null", `{"delay":null}`, 200, nil},
		{"negative", `{"delay":-5}`, 200, nil},
		{"failure", `{"delay":74}`, 503, nil},
		{"redirect", "", 302, nil},
		{"valid", `{"delay":74}`, 200, float64(74)},
		{"explicit zero", `{"delay":0}`, 200, float64(0)},
	} {
		t.Run(tc.name, func(t *testing.T) {
			api := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				if r.URL.Path != "/proxies/proxy/delay" || r.URL.Query().Get("url") != "https://example.com" ||
					r.URL.Query().Get("timeout") != "8000" || r.Header.Get("Authorization") != "Bearer local-test" {
					t.Error("check escaped the authenticated proxy delay endpoint")
					w.WriteHeader(500)
					return
				}
				if tc.code == http.StatusFound {
					w.Header().Set("Location", "/unexpected")
				}
				w.WriteHeader(tc.code)
				fmt.Fprint(w, tc.body)
			}))
			defer api.Close()
			old := int64(21)
			s := &service{state: "running", activeProfile: "current", verified: true, verifiedAt: time.Now(), latencyMs: &old,
				apiAddress: strings.TrimPrefix(api.URL, "http://"), apiSecret: "local-test"}
			reply := proxyHealthRequest(s)
			var got map[string]any
			if err := json.Unmarshal(reply.Body.Bytes(), &got); err != nil {
				t.Fatal(err)
			}
			if got["activeProfile"] != "current" || got["state"] != "running" {
				t.Fatalf("lost current session: %s", reply.Body)
			}
			wantCode := http.StatusBadRequest
			if tc.wantDelay != nil {
				wantCode = http.StatusOK
			}
			if reply.Code != wantCode || got["verified"] != (tc.wantDelay != nil) || got["latencyMs"] != tc.wantDelay {
				t.Fatalf("want HTTP %d and delay %v, got %d %s", wantCode, tc.wantDelay, reply.Code, reply.Body)
			}
		})
	}
}

func TestProxyHealthSuperseded(t *testing.T) {
	for _, tc := range []struct {
		name                string
		firstCode, nextCode int
	}{
		{"newer check failed", 200, 502},
		{"newer check succeeded", 502, 200},
		{"control changed before core replacement", 200, 0},
	} {
		t.Run(tc.name, func(t *testing.T) {
			var calls atomic.Int32
			s := &service{state: "running", apiSecret: "local-test"}
			api := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				code := tc.nextCode
				if calls.Add(1) == 1 {
					code = tc.firstCode
					// Complete the superseding operation before replying to the original check.
					if tc.nextCode == 0 {
						_, _, finish := s.beginControl(t.Context())
						finish()
					} else {
						newer := proxyHealthRequest(s)
						if (newer.Code == http.StatusOK) != (tc.nextCode == http.StatusOK) {
							t.Errorf("unexpected newer reply: %d %s", newer.Code, newer.Body)
						}
					}
				}
				w.WriteHeader(code)
				fmt.Fprint(w, `{"delay":35}`)
			}))
			defer api.Close()
			s.apiAddress = strings.TrimPrefix(api.URL, "http://")
			reply := proxyHealthRequest(s)
			if reply.Code != http.StatusConflict {
				t.Fatalf("superseded result accepted: %d %s", reply.Code, reply.Body)
			}
			if tc.nextCode == http.StatusOK {
				if !s.verified || s.latencyMs == nil || *s.latencyMs != 35 || s.lastError != "" {
					t.Fatalf("superseded failure replaced fresh result: %+v", s.statusView())
				}
			} else if s.verified || s.latencyMs != nil {
				t.Fatalf("superseded success published a delay: %+v", s.statusView())
			}
		})
	}
}

func TestProxyHealthExpiresEvenWhenStatusIsLocked(t *testing.T) {
	delay := int64(21)
	s := &service{state: "running", verified: true, verifiedAt: time.Now().Add(-30 * time.Second), latencyMs: &delay}
	s.ensureStatusCache()
	check := func(fresh bool, want any) {
		t.Helper()
		w := httptest.NewRecorder()
		s.writeStatus(w)
		var view map[string]any
		if err := json.Unmarshal(w.Body.Bytes(), &view); err != nil {
			t.Fatal(err)
		}
		if view["state"] != "running" || view["verified"] != fresh || view["latencyMs"] != want {
			t.Fatalf("unexpected status: %s", w.Body)
		}
	}
	check(true, float64(21))
	s.mu.Lock()
	func() {
		defer s.mu.Unlock()
		check(true, float64(21))
		// Advance both stored timestamps without sleeping or republishing.
		snapshot := *s.statusCache.Load()
		if !snapshot.verifiedAt.Equal(s.verifiedAt) {
			t.Fatal("publication changed the measurement time")
		}
		s.verifiedAt = time.Now().Add(-time.Minute)
		snapshot.verifiedAt = s.verifiedAt
		s.statusCache.Store(&snapshot)
		check(false, nil)
	}()
	check(false, nil)
	s.verifiedAt = time.Now().Add(time.Hour)
	check(false, nil)
}

func TestProxyHealthUnverifiedStatusHidesPreviousDelay(t *testing.T) {
	// Endpoint DNS failure can invalidate verification while the core still runs.
	old := int64(21)
	s := &service{state: "running", verified: false, latencyMs: &old}
	r := httptest.NewRequest(http.MethodGet, "/v1/status", nil)
	r.Header.Set("Authorization", "Bearer "+s.token)
	w := httptest.NewRecorder()
	s.handler(w, r)
	var got map[string]any
	if err := json.Unmarshal(w.Body.Bytes(), &got); err != nil {
		t.Fatal(err)
	}
	if w.Code != http.StatusOK || got["verified"] != false || got["latencyMs"] != nil {
		t.Fatalf("unverified status still has a delay: %d %s", w.Code, w.Body)
	}
}

func TestProbeXHTTPTransport(t *testing.T) {
	// An unrelated TCP listener on the HTTP/3 port must not count as a ping.
	listener, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer listener.Close()
	base := "vless://00000000-0000-4000-8000-000000000001@" + listener.Addr().String() + "?type=xhttp&security=tls&sni=front.example&alpn="
	udp := probeContext(t.Context(), base+"h3")
	if udp["ok"] != false || udp["latencyMs"] != nil || !strings.Contains(fmt.Sprint(udp["error"]), "UDP") {
		t.Errorf("unexpected HTTP/3 measurement: %+v", udp)
	}
	tcp := probeContext(t.Context(), base+"h2")
	if tcp["ok"] != true || tcp["kind"] != "tcp" || tcp["latencyMs"] == nil {
		t.Errorf("missing HTTP/2 measurement: %+v", tcp)
	}
}
