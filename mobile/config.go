// Package main builds the Android JNI shared library. No desktop service,
// local API listener or Linux routing controller runs in the app process.
package main

import (
	"encoding/json"
	"errors"
	"net/netip"
	"strings"

	"github.com/sagernet/sing-box/experimental/libbox"
	"velum/daemon/profile"
	"velum/daemon/wireguardprofile"
)

type request struct {
	URI        string                     `json:"uri"`
	Settings   profile.ConnectionSettings `json:"settings"`
	Exclusions []string                   `json:"exclusions"`
}

func parseRequest(body []byte) (request, error) {
	var r request
	if len(body) > 1<<20 || json.Unmarshal(body, &r) != nil ||
		r.Settings.Mode != "tun" || r.Settings.Interface != "" || r.Settings.Validate(true) != nil ||
		!profile.ValidGeoSelection(body) || !validWireGuardRequest(body) {
		return request{}, errors.New("invalid VPN settings")
	}
	for _, rule := range r.Settings.Rules {
		if rule.Type == "process" {
			return request{}, errors.New("desktop process rules are unsupported")
		}
	}
	if r.Settings.Fragment && profile.IsXHTTP(r.URI) {
		return request{}, errors.New("XHTTP does not support fragmentation")
	}
	return r, nil
}

// Resolve through Android's physical Network before establishing or switching
// the VPN. Keep TLS identity separate from the numeric transport address.
func prepare(body []byte, address string) (string, error) {
	r, err := parseRequest(body)
	if err != nil {
		return "", err
	}
	return prepareNative(r, address)
}

func prepareNative(r request, address string) (string, error) {
	if strings.HasPrefix(r.URI, wireguardprofile.Scheme) {
		cfg, err := wireguardprofile.BuildAndroidConfig(r.URI, address, r.Settings, r.Exclusions)
		if err != nil {
			return "", err
		}
		return checkMobileConfig(cfg)
	}
	out, err := profile.Outbound(r.URI)
	if err != nil {
		return "", err
	}
	ip, err := netip.ParseAddr(address)
	if err != nil || ip.Zone() != "" || ip.IsUnspecified() || ip.IsMulticast() ||
		netip.MustParsePrefix("172.28.0.0/30").Contains(ip.Unmap()) ||
		netip.MustParsePrefix("fdfe:7665:6c75::/126").Contains(ip) {
		return "", errors.New("invalid transport address")
	}
	server := out["server"].(string)
	if literal, e := netip.ParseAddr(server); e == nil && literal.Unmap() != ip.Unmap() {
		return "", errors.New("literal mismatch")
	}
	if tls, ok := out["tls"].(map[string]any); ok && tls["server_name"] == nil {
		tls["server_name"] = server
	}
	out["server"] = ip.Unmap().String()
	return mobileConfig(r, out)
}

func mobileConfig(r request, out map[string]any) (string, error) {
	cfg, err := profile.BuildConfigForOS(out, true, "", r.Settings, "android")
	if err != nil {
		return "", err
	}
	if err = profile.ApplyExclusions(cfg, r.Exclusions); err != nil {
		return "", err
	}
	return checkMobileConfig(cfg)
}

func checkMobileConfig(cfg map[string]any) (string, error) {
	cfg["log"] = map[string]any{"disabled": true}
	data, err := json.Marshal(cfg)
	if err != nil {
		return "", err
	}
	config := string(data)
	clear(data)
	if err = libbox.CheckConfig(config); err != nil {
		return "", err
	}
	return config, nil
}

// Only the canonical numeric authority crosses JNI during a .conf import.
// The stored URI is independently checked again on every connect and restore.
func wireGuardEndpoint(config []byte) string {
	p, err := wireguardprofile.ImportBytes(config)
	if err != nil {
		return ""
	}
	return p.Authority()
}

func endpoint(body []byte) string {
	r, err := parseRequest(body)
	if err != nil {
		return ""
	}
	var host string
	if strings.HasPrefix(r.URI, wireguardprofile.Scheme) {
		p, err := wireguardprofile.Decode(r.URI)
		if err != nil {
			return ""
		}
		host = p.Server()
	} else if profile.IsXHTTP(r.URI) {
		parsed, err := profile.ParseXHTTP(r.URI)
		if err != nil {
			return ""
		}
		host = parsed.Server
	} else {
		out, err := profile.Outbound(r.URI)
		if err != nil {
			return ""
		}
		host, _ = out["server"].(string)
	}
	// JNI NewStringUTF uses modified UTF-8. Only DNS A-labels and literal
	// addresses are passed to it (international names use punycode).
	if len(host) > 253 || strings.IndexFunc(host, func(r rune) bool { return r < 33 || r > 126 }) >= 0 {
		return ""
	}
	return host
}

func main() {}
