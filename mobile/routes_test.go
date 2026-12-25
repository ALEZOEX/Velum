//go:build android || velum_overlay

package main

import (
	"context"
	"encoding/json"
	"net"
	"testing"

	"github.com/sagernet/sing-box/adapter"
	"github.com/sagernet/sing-box/experimental/clashapi/trafficontrol"
	"github.com/sagernet/sing-box/option"
	"github.com/sagernet/sing-box/route/rule"
)

type testTracker struct{ data trafficontrol.TrackerMetadata }

func (t testTracker) Metadata() trafficontrol.TrackerMetadata { return t.data }
func (testTracker) Close() error                              { return nil }

type testRoute struct {
	adapter.Rule
	label string
}

func (r testRoute) String() string { return r.label }

type testDirect struct{ adapter.Outbound }

func (testDirect) Type() string { return "direct" }
func (testDirect) Tag() string  { return "direct" }

type testOutbounds struct{ adapter.OutboundManager }

func (testOutbounds) Outbound(tag string) (adapter.Outbound, bool) {
	return testDirect{}, tag == "direct"
}

func TestRouteSnapshotIsPrivateAndActiveOnly(t *testing.T) {
	if mobileRoutes(nil) != nil {
		t.Fatal("missing tracker reported as an empty table")
	}
	manager := trafficontrol.NewManager()
	add := func(id byte, label string, chain ...string) testTracker {
		var row testTracker
		row.data.ID[0] = id
		row.data.Chain = chain
		row.data.Metadata.Domain = "hidden.example"
		if label != "" {
			row.data.Rule = testRoute{label: label}
		}
		manager.Join(row)
		return row
	}
	add(1, "domain_suffix=one.example", "direct")
	add(2, "domain=two.example", "direct")
	add(3, "", "proxy")
	add(4, "rule_set=geosite:telegram", "proxy")
	add(5, "rule_set=private", "secret", "direct")
	gone := add(6, "ip_cidr=192.0.2.0/24", "proxy")
	manager.Leave(gone)
	var dns testTracker
	dns.data.ID[0] = 7
	dns.data.OutboundType = "dns"
	manager.Join(dns)
	add(8, "domain_suffix=three.example", "direct")
	const expected = `{"entries":[{"kind":"domain","action":"direct","count":2},{"kind":"domainExact","action":"direct","count":1},{"kind":"final","action":"proxy","count":1},{"kind":"geosite:telegram","action":"proxy","count":1},{"kind":"unknown","action":"unknown","count":1}]}`
	if result := string(mobileRoutes(manager)); result != expected {
		t.Errorf("unexpected summary: %s", result)
	}
}

func TestServiceTrackerIsScopedToCandidate(t *testing.T) {
	if err := setupPlatform(t.TempDir()); err != nil {
		t.Fatal(err)
	}
	const config = `{"log":{"disabled":true},"outbounds":[{"type":"direct","tag":"direct"}]}`
	platform := &androidPlatform{fd: -1, name: "test0", index: 42, mtu: 1500}
	service, current, err := newMobileService(config, platform)
	if err != nil {
		t.Fatal(err)
	}
	defer service.Close()
	if err := service.Start(); err != nil {
		t.Fatal(err)
	}
	if current == nil || preparingRoutes.Load() != nil {
		t.Fatal("missing or retained tracker")
	}
	// Use the core's TCP tracker over a memory pipe, without any real
	// listener or protected socket. Closing it must remove the route.
	local, peer := net.Pipe()
	defer peer.Close()
	tracker := trafficontrol.NewTCPTracker(local, current,
		adapter.InboundContext{Domain: "private.example"}, testOutbounds{},
		testRoute{label: "port_range=1000-1100"}, testDirect{})
	candidate, next, err := newMobileService(config, platform)
	if err != nil {
		t.Fatal(err)
	}
	defer candidate.Close()
	if next == current || string(mobileRoutes(next)) != `{"entries":[]}` {
		t.Fatal("routes leaked across candidates")
	}
	const listener = `{"log":{"disabled":true},"experimental":{"clash_api":{"external_controller":"127.0.0.1:0"}}}`
	if box, tracker, err := newMobileService(listener, platform); err == nil || tracker != nil || box != nil {
		if box != nil {
			_ = box.Close()
		}
		t.Fatal("unexpected external controller")
	}
	if preparingRoutes.Load() != nil || string(mobileRoutes(current)) != `{"entries":[{"kind":"port","action":"direct","count":1}]}` {
		t.Fatal("active tracker lost after failed preparation")
	}
	if err := tracker.Close(); err != nil {
		t.Fatal(err)
	}
	if string(mobileRoutes(current)) != `{"entries":[]}` {
		t.Fatal("closed connection still reported")
	}
}

func TestRouteSnapshotCoreSelectors(t *testing.T) {
	manager := trafficontrol.NewManager()
	for i, row := range []struct {
		raw   string
		chain []string
	}{
		{`{"rule_set":["geoip:ru"],"outbound":"direct"}`, []string{"direct"}},
		{`{"rule_set":["geosite:telegram"],"outbound":"proxy"}`, []string{"proxy"}},
		{`{"rule_set":["geosite:telegram","geosite:private"],"outbound":"direct"}`, []string{"private"}},
		{`{"ip_cidr":"192.0.2.7/32","outbound":"direct"}`, []string{"direct"}},
		{`{"ip_cidr":"2001:db8::7/128","outbound":"direct"}`, []string{"direct"}},
		{`{"ip_cidr":"192.0.2.0/24","outbound":"proxy"}`, []string{"proxy"}},
		{`{"port_range":"1000:1100","outbound":"direct"}`, nil},
		{`{"network":"tcp","outbound":"direct"}`, []string{"direct", "proxy"}},
		{`{"protocol":"quic","outbound":"proxy"}`, []string{"PROXY"}},
		{"", nil},
	} {
		var tracker testTracker
		tracker.data.ID[0] = byte(i + 1)
		tracker.data.Chain = row.chain
		tracker.data.Metadata.Domain = "hidden.example"
		if row.raw != "" {
			var options option.Rule
			if err := json.Unmarshal([]byte(row.raw), &options); err != nil {
				t.Fatal(err)
			}
			r, err := rule.NewRule(context.Background(), nil, options, true)
			if err != nil {
				t.Fatal(err)
			}
			tracker.data.Rule = r
		}
		manager.Join(tracker)
	}
	const want = `{"entries":[{"kind":"cidr","action":"proxy","count":1},{"kind":"final","action":"unknown","count":1},{"kind":"geoip:ru","action":"direct","count":1},{"kind":"geosite:telegram","action":"proxy","count":1},{"kind":"ip","action":"direct","count":2},{"kind":"port","action":"unknown","count":1},{"kind":"protocol","action":"unknown","count":2},{"kind":"unknown","action":"unknown","count":1}]}`
	if got := string(mobileRoutes(manager)); got != want {
		t.Errorf("unexpected summary: %s", got)
	}
}
