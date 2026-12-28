package main

import (
	"encoding/json"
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

func TestRouteKindsFromCore(t *testing.T) {
	// ProtectMixedNames replays a selector for named mixed-inbound requests.
	const named = "inbound=local && !(ip_version=4 || ip_version=6)"
	for rule, want := range map[string]string{
		"ip_cidr=192.0.2.8/32 => route(direct)":                          "ip",
		"ip_cidr=2001:db8::8/128 => route(proxy)":                        "ip",
		"ip_cidr=192.0.2.0/24 => route(proxy)":                           "cidr",
		"ip_cidr=2001:db8::/64 => route(direct)":                         "cidr",
		"ip_cidr=secret => route(direct)":                                "unknown",
		"rule_set=geoip:ru => route(proxy)":                              "geoip:ru",
		"rule_set=[geosite:telegram geosite:epicgames] => route(proxy)":  "unknown",
		"rule_set=geosite:private => route(direct)":                      "unknown",
		named + " && rule_set=geosite:epicgames => route(direct)":        "geosite:epicgames",
		named + " && domain=private.example => route(proxy)":             "domainExact",
		named + " => route(proxy)":                                       "final",
		"inbound=private && rule_set=geosite:epicgames => route(direct)": "unknown",
		"domain => route(proxy)":                                         "unknown",
		"domain= => route(proxy)":                                        "unknown",
		"domain=private.example || port=443 => route(proxy)":             "unknown",
		"final": "final",
		"":      "unknown",
	} {
		if got := routeKind(rule); got != want {
			t.Errorf("routeKind(%q) = %q, want %q", rule, got, want)
		}
	}
}

func TestRouteActionRequiresOneKnownChainTag(t *testing.T) {
	items := []*trackedRoute{
		{Rule: "final"},
		{Rule: "domain=private.example => route(proxy)"},
		{Rule: "domain=private.example => route(direct)", Chains: []string{"direct", "proxy"}},
		{Rule: "domain=private.example => route(direct)", Chains: []string{"private"}},
		{Rule: "domain=private.example => route(direct)", Chains: []string{"direct "}},
		{Rule: "private=secret => route(proxy)", Chains: []string{"proxy"}},
	}
	groups, ok := summarizeRoutes(items)
	if !ok {
		t.Fatal("valid routes rejected")
	}
	got, err := json.Marshal(groups)
	const want = `[{"kind":"domainExact","action":"unknown","count":4},{"kind":"final","action":"unknown","count":1},{"kind":"unknown","action":"proxy","count":1}]`
	if err != nil || string(got) != want {
		t.Errorf("unexpected summary: %s (%v)", got, err)
	}
}

func TestLiveRoutesConnectionList(t *testing.T) {
	for _, list := range []string{`[]`, `null`, `[null]`, `[{"rule":"private=secret","chains":["direct"]},null]`} {
		t.Run(list, func(t *testing.T) {
			server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				fmt.Fprintf(w, `{"connections":%s}`, list)
			}))
			defer server.Close()
			s := service{token: "test", apiSecret: "private-token", state: "running", apiAddress: strings.TrimPrefix(server.URL, "http://")}
			r := httptest.NewRequest(http.MethodGet, "/v1/routes", nil)
			r.Header.Set("Authorization", "Bearer test")
			w := httptest.NewRecorder()
			s.handler(w, r)
			wantStatus := http.StatusServiceUnavailable
			wantBody := `{"error":"Список соединений недоступен. Проверьте состояние VPN."}`
			if list == "[]" {
				wantStatus = http.StatusOK
				wantBody = `{"entries":[]}`
			}
			if w.Code != wantStatus || strings.TrimSpace(w.Body.String()) != wantBody {
				t.Errorf("unexpected route response: %d %s", w.Code, w.Body.String())
			}
		})
	}
}
