//go:build geo_review && velum_overlay

package main

import (
	"io/fs"
	"os"
	"path"
	"path/filepath"
	"reflect"
	"slices"
	"strings"
	"testing"

	"github.com/sagernet/sing-box/adapter"
	"github.com/sagernet/sing-box/log"
	"github.com/sagernet/sing-box/option"
	"github.com/sagernet/sing-box/route"
	"github.com/sagernet/sing-box/route/rule"
	"github.com/sagernet/sing/common/json"
	M "github.com/sagernet/sing/common/metadata"
	"github.com/sagernet/sing/service"
	"velum/daemon/geodata"
)

func TestMobileGeoSplitProfile(t *testing.T) {
	const body = `{"uri":"socks5://192.0.2.1:1080","exclusions":[],"settings":{
		"mode":"tun","routeMode":"rules","rules":[
			{"type":"geosite","value":"category-ads","action":"block"},
			{"type":"geosite","value":"win-spy","action":"block"},
			{"type":"domain","value":"ru","action":"direct"},
			{"type":"domain","value":"su","action":"direct"},
			{"type":"cidr","value":"10.0.0.0/8","action":"direct"},
			{"type":"cidr","value":"172.16.0.0/12","action":"direct"},
			{"type":"cidr","value":"192.168.0.0/16","action":"direct"},
			{"type":"domain","value":"proxy.example","action":"proxy"},
			{"type":"domain","value":"game.example","action":"proxy"},
			{"type":"geosite","value":"category-ru","action":"direct"},
			{"type":"geoip","value":"ru","action":"direct"},
			{"type":"protocol","value":"tcp","action":"proxy"},
			{"type":"protocol","value":"udp","action":"proxy"}
		]}}`
	root, err := os.OpenRoot(os.Getenv("VELUM_GEO_SNAPSHOTS"))
	if err != nil {
		t.Fatal(err)
	}
	defer root.Close()
	base := t.TempDir()
	if err := os.Mkdir(geoDir(base), 0700); err != nil {
		t.Fatal(err)
	}
	ids := []string{"geosite:category-ads", "geosite:win-spy", "geosite:category-ru", "geoip:ru"}
	sets := make(map[string]geodata.Set)
	for _, id := range ids {
		entry, ok := geodata.Lookup(id)
		if !ok {
			t.Fatalf("unknown set %s", id)
		}
		kind, name, _ := strings.Cut(id, ":")
		data, err := fs.ReadFile(root.FS(), path.Join(entry.Version, "geo", kind, name+".json"))
		if err != nil {
			t.Fatal(err)
		}
		sets[id], err = geodata.Parse(id, data)
		if err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(filepath.Join(geoDir(base), entry.SHA256+".json"), data, 0600); err != nil {
			t.Fatal(err)
		}
	}
	cfg, bridge, err := prepareSession([]byte(body), "192.0.2.1", base)
	if err != nil || bridge != nil {
		bridge.close()
		t.Fatalf("native profile preparation failed: %v", err)
	}
	checkMobileGeoRules(t, cfg, ids, ids[:3], sets)

	var opts struct {
		Route option.RouteOptions
		DNS   struct {
			Rules   []option.DNSRule
			Servers []map[string]any
			Final   string
		}
		Inbounds []map[string]any
	}
	ctx := service.ContextWithDefaultRegistry(t.Context())
	if err := json.UnmarshalContext(ctx, []byte(cfg), &opts); err != nil {
		t.Fatal(err)
	}
	if len(opts.Inbounds) != 1 || opts.Inbounds[0]["type"] != "tun" || opts.Inbounds[0]["auto_route"] != false {
		t.Fatalf("unexpected Android inbounds: %v", opts.Inbounds)
	}
	for key := range opts.Inbounds[0] {
		if strings.Contains(key, "exclude") {
			t.Fatalf("unexpected exclusion %s", key)
		}
	}
	var networks []string
	for i, r := range opts.Route.Rules {
		o := r.DefaultOptions
		if o.IPIsPrivate || o.SourceIPIsPrivate || len(o.SourceIPCIDR) != 0 || o.Invert {
			t.Fatalf("unexpected network selector at route[%d]", i)
		}
		networks = append(networks, o.IPCIDR...)
	}
	if !slices.Equal(networks, []string{"10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16"}) {
		t.Fatalf("unexpected network exceptions: %v", networks)
	}
	wantServers := []map[string]any{
		{"type": "https", "tag": "remote", "server": "1.1.1.1", "path": "/dns-query", "detour": "proxy"},
		{"type": "local", "tag": "direct-dns"},
	}
	if !reflect.DeepEqual(opts.DNS.Servers, wantServers) || opts.DNS.Final != "remote" || opts.Route.Final != "proxy" {
		t.Fatalf("unexpected servers or defaults: %v %s %s", opts.DNS.Servers, opts.DNS.Final, opts.Route.Final)
	}

	// Bind only inline selectors. No router, inbound, resolver or outbound is started.
	factory := log.NewNOPFactory()
	router := route.NewRouter(ctx, factory, opts.Route, option.DNSOptions{})
	service.MustRegister[adapter.Router](ctx, router)
	defer router.Close()
	if err := router.Initialize(opts.Route.Rules, opts.Route.RuleSet); err != nil {
		t.Fatal(err)
	}
	traffic := router.Rules()
	var dns []adapter.Rule
	for _, o := range opts.DNS.Rules {
		r, err := rule.NewDNSRule(ctx, factory.NewLogger("dns"), o, true)
		if err != nil {
			t.Fatal(err)
		}
		defer r.Close()
		dns = append(dns, r)
	}
	if len(traffic) != 15 || len(dns) != 7 || traffic[0].Action().Type() != "sniff" {
		t.Fatalf("unexpected traffic or DNS rules: %d / %d", len(traffic), len(dns))
	}
	for _, rules := range [][]adapter.Rule{traffic, dns} {
		for _, r := range rules {
			if err := r.Start(); err != nil {
				t.Fatal(err)
			}
		}
	}
	// Check the first matching rule as well as its action. A proxy fallback
	// alone must not mask missing TCP/UDP selectors or misplaced exclusions.
	check := func(rules []adapter.Rule, meta adapter.InboundContext, index int, want string) {
		t.Helper()
		for i, r := range rules {
			meta.ResetRuleCache()
			if !adapter.IsFinalAction(r.Action()) || !r.Match(&meta) {
				continue
			}
			got := r.Action().Type()
			switch a := r.Action().(type) {
			case *rule.RuleActionRoute:
				got = a.Outbound
			case *rule.RuleActionDNSRoute:
				got = a.Server
			}
			if i != index || got != want {
				t.Errorf("%s %s %s: got [%d] %s, want [%d] %s", meta.Network, meta.Domain, meta.Destination, i, got, index, want)
			}
			return
		}
		if index != -1 {
			t.Errorf("%s %s %s: missing [%d] %s", meta.Network, meta.Domain, meta.Destination, index, want)
		}
	}
	for _, tc := range []struct {
		domain, ip string
		routeIndex int
		outbound   string
		dnsIndex   int
		server     string
	}{
		{"doubleclick.net", "10.0.0.1", 2, "reject", 0, "reject"},
		{"telemetry.microsoft.com", "192.168.1.1", 3, "reject", 1, "reject"},
		{"example.ru", "192.0.2.2", 4, "direct", 2, "direct-dns"},
		{"example.su", "192.0.2.2", 5, "direct", 3, "direct-dns"},
		{"cdn.proxy.example", "2.16.20.1", 9, "proxy", 4, "remote"},
		{"game.example", "2.16.20.1", 10, "proxy", 5, "remote"},
		{"vk.com", "192.0.2.2", 11, "direct", 6, "direct-dns"},
	} {
		check(dns, adapter.InboundContext{Domain: tc.domain}, tc.dnsIndex, tc.server)
		for _, network := range []string{"tcp", "udp"} {
			check(traffic, adapter.InboundContext{Domain: tc.domain, Network: network, Destination: M.ParseSocksaddrHostPort(tc.ip, 443)}, tc.routeIndex, tc.outbound)
		}
	}
	check(dns, adapter.InboundContext{Domain: "unknown.example"}, -1, "remote")
	for n, network := range []string{"tcp", "udp"} {
		meta := adapter.InboundContext{Network: network, Protocol: "dns", Destination: M.ParseSocksaddrHostPort("10.0.0.1", 53)}
		check(traffic, meta, 1, "hijack-dns")
		meta.Protocol = ""
		for ip, index := range map[string]int{"10.1.2.3": 6, "172.31.0.1": 7, "192.168.1.1": 8, "2.16.20.1": 12} {
			meta.Destination = M.ParseSocksaddrHostPort(ip, 443)
			check(traffic, meta, index, "direct")
		}
		for _, ip := range []string{"172.32.0.1", "192.0.2.2", "2001:db8::1"} {
			meta.Destination = M.ParseSocksaddrHostPort(ip, 443)
			check(traffic, meta, 13+n, "proxy")
		}
	}
}
