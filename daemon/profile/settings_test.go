package profile_test

import (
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
