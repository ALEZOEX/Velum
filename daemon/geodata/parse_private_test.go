package geodata

import "testing"

func TestCIDRSpanningExcludedAddresses(t *testing.T) {
	for _, prefix := range []string{"8.0.0.0/5", "172.0.0.0/11", "192.128.0.0/10", "f800::/5",
		"126.0.0.0/7", "169.252.0.0/14", "192.0.0.0/2", "240.0.0.0/4", "fe00::/8"} {
		if cidr(prefix) != "" {
			t.Errorf("accepted network spanning excluded addresses %s", prefix)
		}
	}
	for _, prefix := range []string{"8.0.0.0/7", "126.0.0.0/8", "240.0.0.0/5", "fe00::/9"} {
		if cidr(prefix) != prefix {
			t.Errorf("rejected adjacent network %s", prefix)
		}
	}
}
