package profile_test

import (
	"reflect"
	"testing"

	"velum/daemon/profile"
)

func TestTypedDNSDialer(t *testing.T) {
	for _, raw := range []string{"192.0.2.1", "tcp://[2001:db8::1]:53", "tls://192.0.2.1", "https://192.0.2.1/direct"} {
		direct, err := profile.DNSServer(raw, "direct-dns", "direct")
		if err != nil {
			t.Fatal(err)
		}
		if _, ok := direct["detour"]; ok {
			t.Fatalf("direct DNS cannot detour through an empty outbound: %v", direct)
		}
		remote, err := profile.DNSServer(raw, "remote", "proxy")
		if err != nil || remote["detour"] != "proxy" {
			t.Fatalf("remote DNS lost its proxy detour: %v, %v", remote, err)
		}
	}
}

func TestDomainDNSOrder(t *testing.T) {
	s := profile.ConnectionSettings{RouteMode: "rules", Rules: []profile.RouteRule{
		{Type: "domain", Action: "proxy", Value: " .Private.Order.TEST "},
		{Type: "cidr", Action: "direct", Value: "192.0.2.0/24"},
		{Type: "domain", Action: "block", Value: "blocked.order.test"},
		{Type: "process", Action: "direct", Value: "browser"},
		{Type: "domain", Action: "direct", Value: "order.test"},
		{Type: "domain", Action: "proxy", Value: "later.order.test"},
	}}
	want := []any{
		map[string]any{"action": "route", "server": "remote", "domain_suffix": []string{"private.order.test"}},
		map[string]any{"action": "reject", "domain_suffix": []string{"blocked.order.test"}},
		map[string]any{"action": "route", "server": "direct-dns", "domain_suffix": []string{"order.test"}},
		map[string]any{"action": "route", "server": "remote", "domain_suffix": []string{"later.order.test"}},
	}
	check := func(want []any) {
		t.Helper()
		cfg, err := profile.BuildConfigWithOutbound(map[string]any{"tag": "proxy"}, true, "", s)
		if err != nil {
			t.Fatal(err)
		}
		dns := cfg["dns"].(map[string]any)
		if dns["final"] != "remote" || !reflect.DeepEqual(dns["rules"], want) {
			t.Fatalf("unexpected DNS policy for %s: %v", s.RouteMode, dns)
		}
	}
	check(want)
	s.RouteMode = "global"
	check([]any{})
}

func TestRejectInvalidResolverBeforeSwitch(t *testing.T) {
	for _, raw := range []string{"0.0.0.0", "224.0.0.1", "udp://[::]:53", "tcp://[ff02::1]:53", "https://[::ffff:0.0.0.0]/dns-query"} {
		for _, action := range []string{"proxy", "direct"} {
			if _, err := profile.DNSServer(raw, "test", action); err == nil {
				t.Errorf("accepted %q for %s", raw, action)
			}
		}
	}
}
