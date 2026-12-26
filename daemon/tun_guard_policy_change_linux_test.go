//go:build linux

package main

import (
	"context"
	"errors"
	"fmt"
	"net/netip"
	"testing"
)

// A direct rule belongs to the profile. Changing it cannot authorize a new
// nft exception, even when the pinned server and interface still match.
func TestGuardProfileReloadDoesNotAuthorizeDirectCIDRs(t *testing.T) {
	const listing = `{"nftables":[{"metainfo":{"json_schema_version":1}},
		{"table":{"name":"velum_guard","family":"inet"}},
		{"rule":{"expr":[{"match":{"left":{"meta":{"key":"oif"}},"op":"==","right":"lab0"}},
		{"match":{"left":{"payload":{"protocol":"%s","field":"daddr"}},"op":"==","right":%s}},
		{"accept":null}]}}]}`
	for _, tc := range []struct{ proto, server, prefix string }{
		{"ip", "192.0.2.1", "192.0.2.0/24"},
		{"ip6", "2001:db8::1", "2001:db8::/64"},
	} {
		t.Run(tc.proto, func(t *testing.T) {
			p := guardPolicy{Endpoint: netip.MustParseAddr(tc.server), Interface: "lab0", Index: 42, Port: 8443, Protocol: "tcp"}
			req := ConnectRequest{
				URI:      "socks5://" + netip.AddrPortFrom(p.Endpoint, p.Port).String(),
				endpoint: &endpointPin{IP: p.Endpoint},
				Settings: ConnectionSettings{Mode: "tun", RouteMode: "rules", Rules: []RouteRule{
					{Action: "direct", Type: "cidr", Value: tc.prefix},
				}},
			}
			if !p.matchesRequest(req, p.Interface) {
				t.Fatal("profile changed the transport pin")
			}
			receipt := func(right string, index int) (string, error) {
				return guardReceipt([]byte(fmt.Sprintf(listing, tc.proto, right)), func(name string) (int, error) {
					if name != p.Interface || index == 0 {
						return 0, errors.New("unknown interface")
					}
					return index, nil
				})
			}
			record := &guardRecord{Checksum: "original"}
			host := fmt.Sprintf("%q", tc.server)
			var err error
			record.Active.Receipt, err = receipt(host, p.Index)
			if err != nil {
				t.Fatal(err)
			}
			check := func(destination string, index int, current *guardRecord) error {
				return requireGuardTable(t.Context(), record, func(context.Context) (string, error) {
					return receipt(destination, index)
				}, func(string, string) (*guardRecord, error) { return current, nil })
			}
			if err := check(host, p.Index, record); err != nil {
				t.Fatal(err)
			}
			prefix := netip.MustParsePrefix(tc.prefix)
			for _, bits := range []int{prefix.Bits(), prefix.Bits() - 1} {
				dst := fmt.Sprintf(`{"prefix":{"addr":"%s","len":%d}}`, prefix.Addr(), bits)
				if err := check(dst, p.Index, record); err == nil {
					t.Errorf("accepted widened destination /%d", bits)
				}
			}
			if err := check(host, 0, record); err == nil {
				t.Error("accepted unknown interface")
			}
			rearmed := *record
			rearmed.Checksum = "new selection"
			if err := check(host, p.Index, &rearmed); err == nil {
				t.Error("accepted re-arm during handover")
			}
		})
	}
}
