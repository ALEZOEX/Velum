// Emit only the Windows routing rules for the isolated owner lab.
// Run from daemon/ with go run ../scripts/tests/windows_selected.go.
package main

import (
	"encoding/json"
	"os"

	"velum/daemon/profile"
)

func main() {
	// Provider subscriptions accept literal IP blocks, not port rules.
	settings := profile.ConnectionSettings{Mode: "tun", RouteMode: "rules", Rules: []profile.RouteRule{
		{Type: "ip", Value: "192.0.2.2", Action: "block"},
		{Type: "ip", Value: "2001:db8:19::2", Action: "block"},
		{Type: "process", Value: "python.exe", Action: "proxy"},
		{Type: "protocol", Value: "tcp", Action: "direct"},
		{Type: "protocol", Value: "udp", Action: "direct"},
	}}
	cfg, err := profile.BuildConfigForOS(map[string]any{"tag": "proxy"}, true, "", settings, "windows")
	if err != nil {
		panic(err)
	}
	inbounds := cfg["inbounds"].([]any)
	tun := inbounds[len(inbounds)-1].(map[string]any)
	if tun["type"] != "tun" || tun["stack"] != "gvisor" {
		panic("Windows process routing requires gVisor before lab overrides")
	}
	if err := json.NewEncoder(os.Stdout).Encode(cfg["route"].(map[string]any)["rules"]); err != nil {
		panic(err)
	}
}
