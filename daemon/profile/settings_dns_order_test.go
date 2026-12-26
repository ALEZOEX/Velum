package profile

import (
	"reflect"
	"testing"

	"velum/daemon/geodata"
)

func TestDNSInterceptionPrecedesPortAndProtocolWithOverlappingGeoSite(t *testing.T) {
	// Both GeoSite names match the direct suffix, but only the first
	// also matches the earlier block. Port and UDP rules apply to traffic.
	settings := ConnectionSettings{
		RouteMode: "rules",
		Rules: []RouteRule{
			{Type: "port", Value: "53", Action: "direct"},
			{Type: "domain", Value: ".Blocked.Order.Test", Action: "block"},
			{Type: "protocol", Value: "udp", Action: "direct"},
			{Type: "geosite", Value: "telegram", Action: "proxy"},
			{Type: "domain", Value: "order.test", Action: "direct"},
		},
		sets: map[string]geodata.Set{
			"geosite:telegram": {Domain: []string{"a.blocked.order.test", "b.order.test"}},
		},
	}
	cfg, err := BuildConfigForOS(map[string]any{"tag": "proxy"}, false, "", settings, "linux")
	if err != nil {
		t.Fatal(err)
	}
	wantRoute := []any{
		map[string]any{"action": "sniff"},
		map[string]any{"action": "hijack-dns", "protocol": "dns"},
		map[string]any{"action": "route", "port": []uint16{53}, "outbound": "direct"},
		map[string]any{"action": "reject", "domain_suffix": []string{"blocked.order.test"}},
		map[string]any{"action": "route", "network": "udp", "outbound": "direct"},
		map[string]any{"action": "route", "rule_set": []string{"geosite:telegram"}, "outbound": "proxy"},
		map[string]any{"action": "route", "domain_suffix": []string{"order.test"}, "outbound": "direct"},
	}
	if got := cfg["route"].(map[string]any)["rules"]; !reflect.DeepEqual(got, wantRoute) {
		t.Errorf("traffic rules = %#v, want %#v", got, wantRoute)
	}
	wantDNS := []any{
		map[string]any{"action": "reject", "domain_suffix": []string{"blocked.order.test"}},
		map[string]any{"action": "route", "rule_set": []string{"geosite:telegram"}, "server": "remote"},
		map[string]any{"action": "route", "domain_suffix": []string{"order.test"}, "server": "direct-dns"},
	}
	dns := cfg["dns"].(map[string]any)
	if dns["final"] != "remote" || !reflect.DeepEqual(dns["rules"], wantDNS) {
		t.Errorf("DNS rules = %#v, final = %v, want %#v with remote fallback", dns["rules"], dns["final"], wantDNS)
	}
}
