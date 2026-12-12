package main

import (
	"net"
	"velum/daemon/profile"
)

type ConnectionSettings = profile.ConnectionSettings
type RouteRule = profile.RouteRule

const (
	linuxTUNTable     = profile.LinuxTUNTable
	linuxTUNRuleStart = profile.LinuxTUNRuleStart
	linuxTUNRuleEnd   = profile.LinuxTUNRuleEnd
)

// primaryServer returns the remote address of the first sing-box outbound.
func primaryServer(cfg map[string]any) string {
	outbounds, ok := cfg["outbounds"].([]any)
	if !ok || len(outbounds) == 0 {
		return ""
	}
	first, ok := outbounds[0].(map[string]any)
	if !ok {
		return ""
	}
	server, _ := first["server"].(string)
	return server
}

// companionServer returns the VLESS address of the Xray companion outbound.
func companionServer(cfg map[string]any) string {
	if cfg == nil {
		return ""
	}
	outbounds, ok := cfg["outbounds"].([]any)
	if !ok || len(outbounds) == 0 {
		return ""
	}
	first, ok := outbounds[0].(map[string]any)
	if !ok {
		return ""
	}
	settings, ok := first["settings"].(map[string]any)
	if !ok {
		return ""
	}
	vnext, ok := settings["vnext"].([]any)
	if !ok || len(vnext) == 0 {
		return ""
	}
	node, ok := vnext[0].(map[string]any)
	if !ok {
		return ""
	}
	address, _ := node["address"].(string)
	return address
}

// excludeTunServer keeps the VPN endpoint outside the tunnel so neither
// sing-box nor the Xray companion can route its own transport back into TUN.
func excludeTunServer(cfg map[string]any, server string) error {
	ip := net.ParseIP(server)
	if ip == nil {
		return nil
	}
	inbounds, ok := cfg["inbounds"].([]any)
	if !ok {
		return nil
	}
	for _, raw := range inbounds {
		inbound, ok := raw.(map[string]any)
		if !ok || inbound["type"] != "tun" {
			continue
		}
		prefix := "/32"
		if ip.To4() == nil {
			prefix = "/128"
		}
		existing, _ := inbound["route_exclude_address"].([]string)
		inbound["route_exclude_address"] = append(existing, ip.String()+prefix)
		return nil
	}
	return nil
}
