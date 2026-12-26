//go:build linux

package main

import (
	"encoding/json"
	"fmt"
	"os"
	"os/exec"
	"testing"
)

// From daemon/: VELUM_GUARD_CROSS_TEST=1 go test -run '^TestGuardReceiptPython$' .
func TestGuardReceiptPython(t *testing.T) {
	if os.Getenv("VELUM_GUARD_CROSS_TEST") != "1" {
		t.Skip("set VELUM_GUARD_CROSS_TEST=1 to compare receipts with the Python CLI")
	}

	// Generate synthetic listings with the CLI's actual rule builder. Serialize
	// before normalization because normalize_ifindices mutates the rules.
	const generate = `
import json
import velum_guard as guard

guard.socket.if_nametoindex = {"lab0": 7, "velum0": 12}.__getitem__
v4 = dict(interface="lab0", index=7, endpoint="192.0.2.1", port=443,
          protocol="tcp", nonce="a"*32, tun=None)
v6 = dict(v4, endpoint="2001:db8::1", source="2001:db8::2",
          neighbor="fe80::1", protocol="udp")
tun = dict(index=12, session="b"*32, group=0x1abcd)
cases = {}
for name, policy, uplink, device, group in [
    ("ipv4", v4, "lab0", None, None),
    ("ipv6", v6, "7", None, None),
    ("ipv4_tun", dict(v4, tun=tun), 7, "velum0", "0x1ABCD"),
    ("ipv6_tun", dict(v6, tun=tun), "lab0", "12", str(tun["group"])),
]:
    guard.check_policy(policy, 2)
    # The IPv6 rules share uplink expressions until the JSON round trip.
    objects = json.loads(json.dumps(guard.rules(policy)))
    for handle, obj in enumerate(objects, 1):
        next(iter(obj.values()))["handle"] = handle
        for expr in obj.get("rule", {}).get("expr", []):
            match = expr.get("match", {})
            key = match.get("left", {}).get("meta", {}).get("key")
            if key == "oif":
                match["right"] = {7: uplink, 12: device}[match["right"]]
            elif key == "oifgroup":
                match["right"] = group
    listing = json.dumps({"nftables": [{"metainfo": {"json_schema_version": 1}}, *objects]})
    normalized = guard.normalize_ifindices(objects)
    assert guard.matches(normalized, policy)
    cases[name] = dict(listing=listing, receipt=guard.digest(normalized))
print(json.dumps(cases))
`
	cmd := exec.Command("python3", "-B", "-c", generate)
	cmd.Dir = "../scripts/linux-guard"
	cmd.Stderr = os.Stderr
	data, err := cmd.Output()
	if err != nil {
		t.Fatal(err)
	}
	var cases map[string]struct{ Listing, Receipt string }
	if err := json.Unmarshal(data, &cases); err != nil {
		t.Fatal(err)
	}
	if len(cases) != 4 {
		t.Fatalf("generated %d listings, want 4", len(cases))
	}
	indexOf := func(name string) (int, error) {
		switch name {
		case "lab0":
			return 7, nil
		case "velum0":
			return 12, nil
		}
		return 0, fmt.Errorf("unexpected interface lookup %q", name)
	}
	for name, tc := range cases {
		t.Run(name, func(t *testing.T) {
			got, err := guardReceipt([]byte(tc.Listing), indexOf)
			if err != nil {
				t.Fatal(err)
			}
			if got != tc.Receipt {
				t.Errorf("Go receipt %q, Python receipt %q", got, tc.Receipt)
			}
		})
	}
}
