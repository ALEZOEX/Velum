//go:build linux

package main

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"net/http"
	"net/http/httptest"
	"net/netip"
	"path/filepath"
	"strings"
	"testing"
)

func TestFailedRoutingSwitchKeepsRunningSession(t *testing.T) {
	for _, tc := range []struct {
		name    string
		dnsErr  error
		cancel  bool
		code    int
		message string
	}{
		{"DNS timeout", context.DeadlineExceeded, false, http.StatusBadRequest, context.DeadlineExceeded.Error()},
		{"DNS error", errors.New("fixture DNS failure"), false, http.StatusBadRequest, "fixture DNS failure"},
		{"late DNS success after cancellation", nil, true, http.StatusConflict, context.Canceled.Error()},
		{"missing routing database", nil, false, http.StatusBadRequest, "geoip:ru"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			s, pin := observedEndpoint(t)
			s.interfaceName = "lo"
			s.geoDir = filepath.Join(t.TempDir(), "empty-geo")
			s.activeProfile, s.verified = "original", true
			cmd := s.cmd
			original := &ConnectRequest{URI: endpointTestURI(), Settings: ConnectionSettings{RouteMode: "global"}}
			s.desired = original

			// A rules-only switch can resolve the same hostname to another IP.
			candidate := ConnectRequest{URI: original.URI, Settings: ConnectionSettings{
				RouteMode: "rules", Rules: []RouteRule{{Action: "direct", Type: "geoip", Value: "ru"}},
			}}
			body, err := json.Marshal(candidate)
			if err != nil {
				t.Fatal(err)
			}
			ctx, cancel := context.WithCancel(t.Context())
			defer cancel()
			s.endpointLookup = func(_ context.Context, host string) (endpointAnswer, error) {
				if host != pin.Host {
					t.Fatalf("unexpected DNS host %q", host)
				}
				if tc.cancel {
					cancel()
				}
				return endpointAnswer{IPs: []netip.Addr{netip.MustParseAddr("192.0.2.2")}}, tc.dnsErr
			}
			req := httptest.NewRequestWithContext(ctx, http.MethodPost, "/v1/connect", bytes.NewReader(body))
			req.Header.Set("Authorization", "Bearer "+s.token)
			reply := httptest.NewRecorder()
			s.handler(reply, req)
			if reply.Code != tc.code || !strings.Contains(reply.Body.String(), tc.message) {
				t.Fatalf("unexpected switch result %d %s", reply.Code, reply.Body)
			}
			if s.cmd != cmd || !s.tunActive || s.endpoint != pin || pin.ctx.Err() != nil || pin.IP.String() != "127.0.0.1" {
				t.Fatal("switch replaced or released the running transport")
			}
			if s.desired != original || s.desired.Settings.RouteMode != "global" || len(s.desired.Settings.Rules) != 0 {
				t.Fatal("failed rules became the reconnect target")
			}
			status := endpointRequest(s, "/v1/status", nil)
			var view struct {
				State, ActiveProfile, Error string
				Verified                    bool
			}
			if err := json.Unmarshal(status.Body.Bytes(), &view); err != nil {
				t.Fatal(err)
			}
			if view.State != "running" || view.ActiveProfile != "original" || !view.Verified || tc.cancel && view.Error != "" {
				t.Fatalf("running status changed after rejected switch: %s", status.Body)
			}
		})
	}
}
