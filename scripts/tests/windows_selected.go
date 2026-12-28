// Emit only the Windows routing rules for the isolated owner lab.
// Run from daemon/ with go run ../scripts/tests/windows_selected.go.
package main

import (
	"encoding/json"
	"os"

	"velum/daemon/profile"
)

func main() {
	// Mirror effectiveSourceRouting(SourceAppMode.only) with one provider block.
	settings := profile.ConnectionSettings{Mode: "tun", RouteMode: "rules", Rules: []profile.RouteRule{
		{Type: "port", Value: "18081", Action: "block"},
		{Type: "process", Value: "python.exe", Action: "proxy"},
		{Type: "protocol", Value: "tcp", Action: "direct"},
		{Type: "protocol", Value: "udp", Action: "direct"},
	}}
	cfg, err := profile.BuildConfigForOS(map[string]any{"tag": "proxy"}, true, "", settings, "windows")
	if err != nil {
		panic(err)
	}
	if err := json.NewEncoder(os.Stdout).Encode(cfg["route"].(map[string]any)["rules"]); err != nil {
		panic(err)
	}
}
