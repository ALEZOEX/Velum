package wireguardprofile

import (
	"encoding/base64"
	"encoding/json"
	"errors"
	"net"
	"net/netip"
	"slices"
	"strconv"
	"strings"

	"velum/daemon/profile"
)

// Scheme is private to the desktop settings file and the authenticated local
// control API. It is not a share link. Only Import accepts raw wg-quick text.
const Scheme = "wireguard://"

// Import validates the subset the desktop can apply without insecure
// fallbacks. Unlike generic wg-quick, the peer never bootstraps through
// system DNS, and the DNS server itself must be reached through this peer.
func Import(text string) (*Profile, error) {
	p, err := Parse([]byte(text))
	if err != nil {
		return nil, errors.New("Проверьте WireGuard .conf: один Interface и один Peer, ключи, Address и AllowedIPs. Команды и дополнительные параметры запрещены")
	}
	host, err := netip.ParseAddr(p.remote.Address)
	if err != nil || netip.MustParsePrefix("172.28.0.0/30").Contains(host) || netip.MustParsePrefix("fdfe:7665:6c75::/126").Contains(host) {
		return nil, errors.New("Для Endpoint WireGuard нужен IP-адрес вне служебной сети Velum и порт")
	}
	if len(p.dns) != 1 || p.dns[0] == host ||
		!slices.ContainsFunc(p.remote.Allowed, func(prefix netip.Prefix) bool { return prefix.Contains(p.dns[0]) }) {
		return nil, errors.New("Укажите один DNS-сервер внутри AllowedIPs, отличный от Endpoint")
	}
	return p, nil
}

func (p Profile) Server() string { return p.remote.Address }
func (p Profile) Port() int      { return int(p.remote.Port) }
func (p Profile) Authority() string {
	return net.JoinHostPort(p.Server(), strconv.Itoa(p.Port()))
}

// Decode never trusts a host supplied separately from the checked key file.
// In particular an edited authority cannot create a physical TUN exception.
func Decode(raw string) (*Profile, error) {
	invalid := errors.New("Повреждён профиль WireGuard. Импортируйте .conf заново")
	rest, ok := strings.CutPrefix(raw, Scheme)
	authority, payload, slash := strings.Cut(rest, "/")
	if !ok || !slash || len(payload) > base64.RawURLEncoding.EncodedLen(MaxBytes) {
		return nil, invalid
	}
	data, err := base64.RawURLEncoding.Strict().DecodeString(payload)
	if err != nil || base64.RawURLEncoding.EncodeToString(data) != payload {
		return nil, invalid
	}
	p, err := Import(string(data))
	clear(data)
	if err != nil || p.Authority() != authority {
		return nil, invalid
	}
	return p, nil
}

// BuildDesktopConfig uses the normal TUN, mixed, DNS and policy compiler.
// The endpoint is the only egress. Never turn AllowedIPs into OS split
// routes, which would send everything else out of the physical interface.
func BuildDesktopConfig(raw string, tun bool, iface string, s profile.ConnectionSettings, exclusions []string) (map[string]any, error) {
	p, err := Decode(raw)
	if err != nil {
		return nil, err
	}
	if tun && s.IPv6 != nil && !*s.IPv6 {
		return nil, errors.New("Включите IPv6 для перехвата обоих семейств адресов в TUN WireGuard")
	}
	if len(exclusions) != 0 || s.RouteMode == "rules" && slices.ContainsFunc(s.Rules, func(r profile.RouteRule) bool { return r.Action == "direct" }) {
		return nil, errors.New("WireGuard не допускает прямой выход. Уберите прямые исключения и выберите профиль без правил direct")
	}
	s.DNS, s.DirectDNS = p.dns[0].String(), ""
	cfg, err := profile.BuildConfigWithOutbound(nil, tun, iface, s)
	if err != nil {
		return nil, err
	}
	encoded, err := p.EndpointJSON("proxy")
	if err != nil {
		return nil, err
	}
	// Keep the ordinary map shape so daemon log redaction visits every key.
	var endpoint map[string]any
	if err := json.Unmarshal(encoded, &endpoint); err != nil {
		return nil, errors.New("Не удалось подготовить WireGuard")
	}
	clear(encoded)
	delete(cfg, "outbounds")
	cfg["endpoints"] = []any{endpoint}
	dns := cfg["dns"].(map[string]any)
	dns["servers"] = dns["servers"].([]any)[:1:1]
	profile.ProtectMixedNames(cfg)
	route := cfg["route"].(map[string]any)
	rules := route["rules"].([]any)
	// Reject new connections from the peer, including those aimed at our
	// own loopback. Preserve sniff and hijack-dns before checking IPs.
	guard := []any{map[string]any{"inbound": "proxy", "action": "reject"}}
	guard = append(guard, rules[:2]...)
	// Mixed inbound names are resolved through the endpoint. WireGuard also
	// enforces peer AllowedIPs on every packet after name resolution.
	guard = append(guard, map[string]any{
		"type": "logical", "mode": "and", "action": "reject",
		"rules": []any{
			map[string]any{"ip_cidr": []string{"0.0.0.0/0", "::/0"}},
			map[string]any{"ip_cidr": p.AllowedIPs(), "invert": true},
		},
	})
	route["rules"] = append(guard, rules[2:]...)
	return cfg, nil
}
