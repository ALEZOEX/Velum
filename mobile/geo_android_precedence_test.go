//go:build geo_review && velum_overlay

package main

import (
	"encoding/json"
	"io/fs"
	"os"
	"path"
	"path/filepath"
	"reflect"
	"testing"

	"velum/daemon/geodata"
	"velum/daemon/profile"
)

func TestMobileGeoAndroidPrecedence(t *testing.T) {
	data, err := os.ReadFile("../docs/examples/routing/five-games-proxy-ru-direct.json")
	if err != nil {
		t.Fatal(err)
	}
	r := request{URI: "socks5://192.0.2.1:1080"}
	if err := json.Unmarshal(data, &r.Settings); err != nil {
		t.Fatal(err)
	}
	r.Settings.Mode = "tun"
	root, err := os.OpenRoot(os.Getenv("VELUM_GEO_SNAPSHOTS"))
	if err != nil {
		t.Fatal(err)
	}
	defer root.Close()
	base := t.TempDir()
	if err := os.Mkdir(geoDir(base), 0700); err != nil {
		t.Fatal(err)
	}
	for _, rule := range r.Settings.Rules {
		entry, ok := geodata.Lookup(rule.Type + ":" + rule.Value)
		if !ok {
			t.Fatalf("unknown preset rule: %+v", rule)
		}
		data, err := fs.ReadFile(root.FS(), path.Join(entry.Version, "geo", rule.Type, rule.Value+".json"))
		if err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(filepath.Join(geoDir(base), entry.SHA256+".json"), data, 0600); err != nil {
			t.Fatal(err)
		}
	}

	// The exact denial precedes Steam. The broader direct suffix must not
	// move ahead of Steam, even for intercepted DNS. Ports affect traffic only.
	r.Settings.Rules = append([]profile.RouteRule{
		{Type: "domainExact", Value: "Login.SteamCommunity.com", Action: "block"},
		{Type: "port", Value: "443", Action: "direct"},
	}, r.Settings.Rules...)
	r.Settings.Rules = append(r.Settings.Rules, profile.RouteRule{Type: "domain", Value: "steamcommunity.com", Action: "direct"})
	prepareRules := func() (string, error) {
		body, err := json.Marshal(r)
		if err != nil {
			t.Fatal(err)
		}
		cfg, bridge, err := prepareSession(body, "192.0.2.1", base)
		if bridge != nil {
			bridge.close()
			t.Fatal("unexpected XHTTP bridge")
		}
		return cfg, err
	}
	cfg, err := prepareRules()
	if err != nil {
		t.Fatal(err)
	}
	type rule = map[string]any
	var result struct {
		Route, DNS struct {
			Rules []rule
			Final string
		}
	}
	if err := json.Unmarshal([]byte(cfg), &result); err != nil {
		t.Fatal(err)
	}
	exact := rule{"domain": []any{"login.steamcommunity.com"}, "action": "reject"}
	traffic := []rule{
		{"action": "sniff"}, {"action": "hijack-dns", "protocol": "dns"}, exact,
		{"port": []any{float64(443)}, "action": "route", "outbound": "direct"},
	}
	dns := []rule{exact}
	for _, site := range []string{"epicgames", "steam", "riot", "xbox", "playstation"} {
		id := []any{"geosite:" + site}
		traffic = append(traffic, rule{"rule_set": id, "action": "route", "outbound": "proxy"})
		dns = append(dns, rule{"rule_set": id, "action": "route", "server": "remote"})
	}
	suffix := []any{"steamcommunity.com"}
	traffic = append(traffic,
		rule{"rule_set": []any{"geoip:ru"}, "action": "route", "outbound": "direct"},
		rule{"domain_suffix": suffix, "action": "route", "outbound": "direct"})
	dns = append(dns, rule{"domain_suffix": suffix, "action": "route", "server": "direct-dns"})
	if result.Route.Final != "proxy" || !reflect.DeepEqual(result.Route.Rules, traffic) {
		t.Errorf("unexpected Android traffic precedence: %+v", result.Route)
	}
	if result.DNS.Final != "remote" || !reflect.DeepEqual(result.DNS.Rules, dns) {
		t.Errorf("unexpected Android DNS precedence: %+v", result.DNS)
	}

	// Android applies package policy through VpnService, outside the profile.
	r.Settings.Rules = append(r.Settings.Rules, profile.RouteRule{Type: "app", Value: "org.example.game", Action: "direct"})
	if cfg, err := prepareRules(); err == nil || cfg != "" {
		t.Fatal("accepted app selector in a route profile")
	}
}
