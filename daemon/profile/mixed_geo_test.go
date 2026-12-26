package profile

import (
	"reflect"
	"testing"

	"velum/daemon/geodata"
)

func TestMixedGeoPriorityAndDNS(t *testing.T) {
	// The exact name matches both sets. Its proxy exception precedes
	// the GeoIP check when CONNECT supplies a name without an address.
	s := ConnectionSettings{RouteMode: "rules", Rules: []RouteRule{
		{Type: "domainExact", Value: "Login.Example.org", Action: "proxy"},
		{Type: "geoip", Value: "ru", Action: "block"},
		{Type: "geosite", Value: "epicgames", Action: "block"},
		{Type: "geosite", Value: "telegram", Action: "direct"},
	}, sets: map[string]geodata.Set{
		"geoip:ru":          {IPCIDR: []string{"192.0.2.0/24"}},
		"geosite:epicgames": {Domain: []string{"login.example.org", "blocked.example.org"}},
		"geosite:telegram":  {DomainSuffix: []string{"example.org"}},
	}}
	cfg, err := BuildConfigForOS(map[string]any{"tag": "proxy"}, false, "", s, "linux")
	if err != nil {
		t.Fatal(err)
	}
	ProtectMixedNames(cfg)
	dns := cfg["dns"].(map[string]any)
	wantDNS := []any{
		map[string]any{"action": "route", "domain": []string{"login.example.org"}, "server": "remote"},
		map[string]any{"action": "reject", "rule_set": []string{"geosite:epicgames"}},
		map[string]any{"action": "route", "rule_set": []string{"geosite:telegram"}, "server": "direct-dns"},
	}
	if dns["independent_cache"] != true || !reflect.DeepEqual(dns["rules"], wantDNS) {
		t.Fatalf("unexpected intercepted DNS policy: %#v", dns)
	}

	rules := cfg["route"].(map[string]any)["rules"].([]any)[2:]
	exception := map[string]any{"action": "route", "domain": []string{"login.example.org"}, "outbound": "proxy"}
	if !reflect.DeepEqual(rules[0], exception) {
		t.Fatalf("exact exception must precede address checks: %#v", rules[0])
	}
	// Reject blocked names before lookup. For a direct candidate, fail
	// closed on empty answers, then replay GeoIP before either GeoSite.
	local := map[string]any{"inbound": "local"}
	unknown := map[string]any{"ip_cidr": []string{"0.0.0.0/0", "::/0"}, "invert": true}
	named := map[string]any{
		"type": "logical", "mode": "or", "invert": true,
		"rules": []any{map[string]any{"ip_version": 4}, map[string]any{"ip_version": 6}},
	}
	check := func(guard map[string]any, id, action string) map[string]any {
		conditions := []any{local, guard}
		if id != "" {
			conditions = append(conditions, map[string]any{"rule_set": []string{id}})
		}
		return map[string]any{"type": "logical", "mode": "and", "rules": conditions, "action": action}
	}
	lookup := check(unknown, "geosite:telegram", "resolve")
	lookup["server"] = "remote"
	fallback := check(unknown, "", "resolve")
	fallback["server"] = "remote"
	direct := check(named, "geosite:telegram", "route")
	direct["outbound"] = "direct"
	want := []any{
		check(unknown, "geosite:epicgames", "reject"),
		lookup,
		check(unknown, "geosite:telegram", "reject"),
		fallback,
		check(unknown, "", "reject"),
		check(named, "geoip:ru", "reject"),
		check(named, "geosite:epicgames", "reject"),
		direct,
	}
	if len(rules) <= len(want) || !reflect.DeepEqual(rules[1:1+len(want)], want) {
		t.Errorf("unexpected mixed route order or guards: %#v", rules)
	}
}
