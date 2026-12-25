package main

import (
	"bytes"
	"encoding/json"
	"net/netip"
	"reflect"
	"testing"

	"golang.org/x/sys/unix"
)

func TestTUNDirectFlows(t *testing.T) {
	tcp := tunFlow{protocol: unix.IPPROTO_TCP}
	udp := tunFlow{protocol: unix.IPPROTO_UDP}
	for _, tc := range []struct {
		key   string
		value any
		want  []tunFlow
	}{
		{"network", "tcp", []tunFlow{tcp}},
		{"network", "udp", []tunFlow{udp}},
		{"protocol", "tls", []tunFlow{tcp}},
		{"protocol", "http", []tunFlow{tcp}},
		{"protocol", "stun", []tunFlow{udp}},
		{"protocol", "quic", []tunFlow{udp}},
		{"protocol", "bittorrent", []tunFlow{tcp, udp}},
		{"process_name", []string{"Launcher"}, []tunFlow{tcp, udp}},
		{"process_path", []string{"/opt/Launcher"}, []tunFlow{tcp, udp}},
		{"domain_suffix", []string{"example.org"}, []tunFlow{tcp, udp}},
		{"domain", []string{"cdn.example.org"}, []tunFlow{tcp, udp}},
		{"protocol", "dns", nil},
		{"rule_set", []string{"unrelated"}, nil},
		{"ip_cidr", []string{"192.0.2.0/24"}, nil},
	} {
		t.Run(tc.key, func(t *testing.T) {
			cfg := map[string]any{"route": map[string]any{"rules": []any{
				map[string]any{"action": "route", "outbound": "direct", tc.key: tc.value},
				map[string]any{"action": "route", "outbound": "proxy", "network": "udp"},
				map[string]any{"action": "reject", "network": "tcp"},
				map[string]any{"action": "route", "outbound": "direct", "ip_cidr": []string{"0.0.0.0/0"}, "port": []uint16{443}},
			}}}
			got, err := tunDirectFlows(cfg)
			mustF2(t, err)
			if !reflect.DeepEqual(got, tc.want) {
				t.Fatalf("selector %s %v: got %+v, want %+v", tc.key, tc.value, got, tc.want)
			}
		})
	}
}

func TestTUNDirectFlowScope(t *testing.T) {
	const mark = 123456
	ports := make([]byte, 4)
	tunEndian.PutUint16(ports, 8070)
	tunEndian.PutUint16(ports[2:], 8080)
	ip := netip.MustParseAddr("198.18.0.1")
	sources := []netip.Addr{ip, ip, netip.IPv4Unspecified(), netip.IPv6Loopback(), netip.MustParseAddr("fd00:18::1")}
	for _, tc := range []struct {
		name  string
		rules string
		port  []byte
	}{
		{"inline GeoIP", `[{"action":"route","outbound":"direct","rule_set":["geoip:lab"]}]`, nil},
		{"inline GeoSite", `[{"action":"route","outbound":"direct","rule_set":["geosite:lab"]}]`, nil},
		{"merged ports", `[
			{"action":"route","outbound":"direct","port":[8080]},
			{"action":"route","outbound":"direct","port_range":["8070:8079"]},
			{"action":"route","outbound":"direct","port_range":["8072:8075"]}
		]`, ports},
	} {
		t.Run(tc.name, func(t *testing.T) {
			var cfg map[string]any
			err := json.Unmarshal([]byte(`{"route":{"rules":`+tc.rules+`,"rule_set":[
				{"tag":"geoip:lab","type":"inline","rules":[{"ip_cidr":["198.19.0.0/24","198.20.0.0/24"]}]},
				{"tag":"geosite:lab","type":"inline","rules":[{"domain_suffix":["fixture.test"]}]}
			]}}`), &cfg)
			mustF2(t, err)
			objects, err := tunDirectFlowRules(cfg, sources, mark)
			mustF2(t, err)
			if len(objects) != 4 {
				t.Fatalf("expected one pair per transport, got %d rules", len(objects))
			}
			for i, o := range objects {
				proto := []byte{unix.IPPROTO_TCP, unix.IPPROTO_UDP}[i/2]
				a, err := tunAttrs(o.Wire)
				mustF2(t, err)
				if !o.marked(mark) || o.Wire[0] != unix.AF_INET || o.Wire[2] != 32 || !bytes.Equal(a[unix.FRA_SRC], ip.AsSlice()) ||
					!bytes.Equal(a[unix.FRA_UID_RANGE], make([]byte, 8)) || !bytes.Equal(a[unix.FRA_IIFNAME], []byte("lo\x00")) ||
					!bytes.Equal(a[unix.FRA_IP_PROTO], []byte{proto}) ||
					!bytes.Equal(a[unix.FRA_DPORT_RANGE], tc.port) || tunValue(a, unix.FRA_PRIORITY) != linuxTUNRuleStart ||
					o.Wire[7] != []byte{unix.FR_ACT_TO_TBL, unix.FR_ACT_UNREACHABLE}[i%2] || tunValue(a, unix.FRA_TABLE) != []uint32{unix.RT_TABLE_MAIN, 0}[i%2] {
					t.Fatalf("unsafe selector in flow rule %d: %+v", i, a)
				}
			}
		})
	}
}

func TestTUNRejectMalformedDirectPorts(t *testing.T) {
	for _, selector := range []string{`"port":[0]`, `"port":[443.5]`, `"port":[65536]`, `"port_range":["2:1"]`, `"port_range":["1:"]`} {
		var cfg map[string]any
		mustF2(t, json.Unmarshal([]byte(`{"route":{"rules":[{"action":"route","outbound":"direct",`+selector+`}]}}`), &cfg))
		if _, err := tunDirectFlows(cfg); err == nil {
			t.Errorf("accepted unsafe selector: %s", selector)
		}
	}
}
