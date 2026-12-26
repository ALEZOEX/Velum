//go:build wfp_lab && wfp_virtual_lab

package wfp

import (
	"errors"
	"math/bits"
	"net/netip"
	"testing"
)

const virtual4 = "192.0.2.1/30"
const virtual6 = "2001:db8:19::1/126"

// Windows expects IP_UNICAST_IF in network order but IPV6_UNICAST_IF in host order.
func virtualIndex(index uint32, ipv4 bool) int {
	if ipv4 {
		return int(bits.ReverseBytes32(index))
	}
	return int(index)
}

func checkVirtualAddresses(addresses []string) error {
	found := map[string]bool{}
	for _, raw := range addresses {
		ip, err := netip.ParsePrefix(raw)
		if err != nil {
			return err
		}
		if ip.Addr().Is6() && ip.Addr().IsLinkLocalUnicast() {
			continue
		}
		if (raw != virtual4 && raw != virtual6) || found[raw] {
			return errors.New("unexpected or duplicate virtual address")
		}
		found[raw] = true
	}
	if len(found) != 2 {
		return errors.New("both virtual families required")
	}
	return nil
}

func TestVirtualScope(t *testing.T) {
	if virtualIndex(0x1234, true) != 0x34120000 || virtualIndex(0x1234, false) != 0x1234 {
		t.Fatal("wrong interface index byte order")
	}
	for _, tc := range []struct {
		name  string
		addrs []string
		ok    bool
	}{
		{"dual", []string{virtual4, virtual6, "fe80::1/64"}, true},
		{"missing family", []string{virtual4}, false},
		{"duplicate", []string{virtual4, virtual4, virtual6}, false},
		{"peer local", []string{virtual4, virtual6, "192.0.2.2/30"}, false},
		{"loopback", []string{"127.0.0.1/8", virtual6}, false},
		{"wrong prefix", []string{virtual4, "2001:db8:19::1/64"}, false},
	} {
		t.Run(tc.name, func(t *testing.T) {
			if (checkVirtualAddresses(tc.addrs) == nil) != tc.ok {
				t.Fatal("unexpected virtual address verdict")
			}
		})
	}
}
