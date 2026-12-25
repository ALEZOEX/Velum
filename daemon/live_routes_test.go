package main

import (
	"fmt"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
)

func TestRouteKindDistinguishesLiteralHostAndSuffix(t *testing.T) {
	if routeKind("domain=private.example => route(direct)") != "domainExact" ||
		routeKind("domain_suffix=private.example => route(direct)") != "domain" {
		t.Fatal("domain selectors merged in active route report")
	}
}

func TestLiveRoutesOnlyAggregatesSameSession(t *testing.T) {
	s := service{token: "test", apiSecret: "first", state: "running"}
	var swap bool
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path != "/connections" || r.Header.Get("Authorization") != "Bearer first" {
			t.Error("wrong core request")
		}
		s.mu.Lock()
		if swap {
			s.apiSecret = "second"
		}
		s.mu.Unlock()
		fmt.Fprint(w, `{"connections":[{"metadata":{"host":"sensitive.test"},"rule":"process_path=/home/test/private => route(direct)","chains":["direct"]},{"rule":"process_path=/secret => route(direct)","chains":["direct"]},{"rule":"rule_set=geosite:epicgames => route(proxy)","chains":["proxy"]},{"chains":["private"],"rule":"private=secret"}]}`)
	}))
	defer server.Close()
	s.apiAddress = strings.TrimPrefix(server.URL, "http://")
	get := func(auth bool) *httptest.ResponseRecorder {
		r := httptest.NewRequest(http.MethodGet, "/v1/routes", nil)
		if auth {
			r.Header.Set("Authorization", "Bearer test")
		}
		w := httptest.NewRecorder()
		s.handler(w, r)
		return w
	}
	if get(false).Code != 401 {
		t.Fatal("unprotected route API")
	}
	reply := get(true)
	want := `{"entries":[{"kind":"geosite:epicgames","action":"proxy","count":1},{"kind":"process","action":"direct","count":2},{"kind":"unknown","action":"unknown","count":1}]}`
	if reply.Code != 200 || strings.TrimSpace(reply.Body.String()) != want {
		t.Fatal(reply.Body.String())
	}
	s.mu.Lock()
	swap = true
	s.mu.Unlock()
	if reply := get(true); reply.Code != 409 || strings.Contains(reply.Body.String(), "entries") {
		t.Fatal("old session leaked")
	}
}
