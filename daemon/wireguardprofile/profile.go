// Package wireguardprofile converts a single, client-side wg-quick profile
// into a sing-box 1.12.12 userspace endpoint. It never performs I/O.
package wireguardprofile

import (
	"bytes"
	"crypto/ecdh"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"net"
	"net/netip"
	"regexp"
	"slices"
	"strconv"
	"strings"
	"unicode/utf8"
)

const (
	MaxBytes      = 64 << 10
	MaxAllowedIPs = 256
	MaxDNS        = 8
	defaultMTU    = 1408
)

// Profile contains credentials. The only method that exports them is
// EndpointJSON. Keep its result out of diagnostics and UI state.
type Profile struct {
	local      []netip.Prefix
	privateKey string
	mtu        uint16
	dns        []netip.Addr
	remote     peer
}

type peer struct {
	Address      string         `json:"address"`
	Port         uint16         `json:"port"`
	PublicKey    string         `json:"public_key"`
	PresharedKey string         `json:"pre_shared_key,omitempty"`
	Allowed      []netip.Prefix `json:"allowed_ips"`
	Keepalive    uint16         `json:"persistent_keepalive_interval,omitempty"`
}

func (Profile) Format(state fmt.State, _ rune) {
	_, _ = state.Write([]byte("<redacted WireGuard profile>"))
}

// DNS returns an independent copy. An endpoint has no DNS field, so the
// caller must explicitly plan DNS policy before using the endpoint.
func (p Profile) DNS() []netip.Addr { return slices.Clone(p.dns) }

// AllowedIPs returns the peer's prefixes, without broadening split routes.
func (p Profile) AllowedIPs() []netip.Prefix { return slices.Clone(p.remote.Allowed) }

var tagPattern = regexp.MustCompile(`^[a-zA-Z0-9][a-zA-Z0-9._-]{0,62}$`)

// EndpointJSON returns one element for the top-level endpoints array.
// The output includes private key material and must not be logged.
func (p *Profile) EndpointJSON(tag string) (json.RawMessage, error) {
	if p == nil || p.privateKey == "" || !tagPattern.MatchString(tag) {
		return nil, errors.New("invalid WireGuard profile or tag")
	}
	return json.Marshal(struct {
		Type       string         `json:"type"`
		Tag        string         `json:"tag"`
		System     bool           `json:"system"`
		MTU        uint16         `json:"mtu"`
		Address    []netip.Prefix `json:"address"`
		PrivateKey string         `json:"private_key"`
		Peers      [1]peer        `json:"peers"`
	}{
		Type: "wireguard", Tag: tag, System: false, MTU: p.mtu,
		Address: p.local, PrivateKey: p.privateKey, Peers: [1]peer{p.remote},
	})
}

// Parse accepts only the documented subset of wg-quick. All error text is
// independent of field contents, including unknown directive names.
func Parse(data []byte) (*Profile, error) {
	if len(data) == 0 || len(data) > MaxBytes || !utf8.Valid(data) {
		return nil, errors.New("invalid WireGuard input size or encoding")
	}
	p := Profile{mtu: defaultMTU}
	section := ""
	seen := make(map[string]bool)
	text := strings.TrimPrefix(string(data), "\ufeff")
	lines := strings.Split(text, "\n")
	for i, line := range lines {
		// A CR is part of a line ending only when followed by LF.
		if i < len(lines)-1 {
			line = strings.TrimSuffix(line, "\r")
		}
		if strings.IndexFunc(line, func(r rune) bool { return r < 32 && r != '\t' || r == 127 }) != -1 {
			return nil, fmt.Errorf("invalid WireGuard character on line %d", i+1)
		}
		line, _, _ = strings.Cut(line, "#")
		line = strings.Trim(line, " \t")
		if line == "" {
			continue
		}
		if strings.IndexFunc(line, func(r rune) bool { return r > 126 }) != -1 {
			return nil, fmt.Errorf("non-ASCII WireGuard directive on line %d", i+1)
		}
		if strings.EqualFold(line, "[Interface]") && section == "" {
			section = "interface"
			continue
		}
		if strings.EqualFold(line, "[Peer]") && section == "interface" {
			section = "peer"
			continue
		}
		name, value, ok := strings.Cut(line, "=")
		name = strings.ToLower(strings.Trim(name, " \t"))
		value = strings.Trim(value, " \t")
		repeat := name == "address" || name == "allowedips" || name == "dns"
		if !ok || section == "" || value == "" || (seen[name] && !repeat) || !p.apply(section, name, value) {
			return nil, fmt.Errorf("unsupported or invalid WireGuard directive on line %d", i+1)
		}
		seen[name] = true
	}
	if len(p.local) == 0 || len(p.remote.Allowed) == 0 || p.remote.Port == 0 ||
		!validKeys(p.privateKey, p.remote.PublicKey, p.remote.PresharedKey) {
		return nil, errors.New("incomplete WireGuard client profile or invalid keys")
	}
	for _, prefix := range p.remote.Allowed {
		if !slices.ContainsFunc(p.local, func(local netip.Prefix) bool {
			return prefix.Addr().Is4() == local.Addr().Is4()
		}) {
			return nil, errors.New("WireGuard route has no local address of its family")
		}
	}
	return &p, nil
}

func (p *Profile) apply(section, name, value string) bool {
	// Clone retained fields so a short key or host cannot keep unrelated
	// user comments and the complete original input alive.
	switch section + "." + name {
	case "interface.privatekey":
		p.privateKey = strings.Clone(value)
	case "interface.mtu":
		mtu, ok := number(value)
		if !ok || mtu < 1280 || mtu > 9000 {
			return false
		}
		p.mtu = mtu
	case "interface.address", "interface.dns", "peer.allowedips":
		for _, part := range strings.Split(value, ",") {
			if !p.add(name, strings.Trim(part, " \t")) {
				return false
			}
		}
	case "peer.publickey":
		p.remote.PublicKey = strings.Clone(value)
	case "peer.presharedkey":
		p.remote.PresharedKey = strings.Clone(value)
	case "peer.endpoint":
		host, port, ok := endpoint(value)
		if !ok {
			return false
		}
		p.remote.Address, p.remote.Port = strings.Clone(host), port
	case "peer.persistentkeepalive":
		if strings.EqualFold(value, "off") {
			return true
		}
		secs, ok := number(value)
		if !ok {
			return false
		}
		p.remote.Keepalive = secs
	default:
		return false
	}
	return true
}

func (p *Profile) add(name, value string) bool {
	if name == "dns" {
		ip, err := netip.ParseAddr(value)
		if err != nil || !unicast(ip) || len(p.dns) >= MaxDNS || slices.Contains(p.dns, ip) {
			return false
		}
		p.dns = append(p.dns, ip)
		return true
	}
	prefix, err := netip.ParsePrefix(value)
	if name == "address" && err != nil {
		ip, e := netip.ParseAddr(value)
		if e != nil || !unicast(ip) {
			return false
		}
		prefix, err = ip.Prefix(ip.BitLen())
	}
	if err != nil || prefix.Addr().Is4In6() {
		return false
	}
	if name == "address" {
		// The pinned stack retains a single source address per family. Preserve
		// its host bits even when the interface has a wider prefix.
		if !unicast(prefix.Addr()) || prefix.Bits() == 0 || subnetBroadcast(prefix, prefix.Addr()) {
			return false
		}
		if slices.ContainsFunc(p.local, func(other netip.Prefix) bool {
			return prefix.Addr().Is4() == other.Addr().Is4()
		}) {
			return false
		}
		p.local = append(p.local, prefix)
	} else {
		if prefix != prefix.Masked() || len(p.remote.Allowed) >= MaxAllowedIPs || slices.Contains(p.remote.Allowed, prefix) {
			return false
		}
		p.remote.Allowed = append(p.remote.Allowed, prefix)
	}
	return true
}

// The WireGuard stack treats the last address of a local IPv4 subnet
// as broadcast, except on /31 and /32. AllowedIPs are only routes.
func subnetBroadcast(local netip.Prefix, addr netip.Addr) bool {
	return addr.Is4() && local.Bits() < 31 && local.Contains(addr) && !local.Contains(addr.Next())
}

func unicast(addr netip.Addr) bool {
	return addr.IsGlobalUnicast() && !addr.Is4In6() && addr.Zone() == ""
}

func number(value string) (uint16, bool) {
	if len(value) == 0 || len(value) > 5 {
		return 0, false
	}
	for i := range value {
		if value[i] < '0' || value[i] > '9' {
			return 0, false
		}
	}
	n, err := strconv.ParseUint(value, 10, 16)
	return uint16(n), err == nil
}

var labelPattern = regexp.MustCompile(`^[a-zA-Z0-9]([a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?$`)

func endpoint(value string) (string, uint16, bool) {
	// Allow horizontal padding around the port separator only. Keep the
	// address, IPv6 brackets and port intact for strict validation below.
	if i := strings.LastIndexByte(value, ':'); i >= 0 {
		host := strings.TrimRight(value[:i], " \t")
		port := strings.TrimLeft(value[i+1:], " \t")
		if len(host)+1+len(port) != len(value) {
			value = host + ":" + port
		}
	}
	host, service, err := net.SplitHostPort(value)
	port, ok := number(service)
	if err != nil || !ok || port == 0 {
		return "", 0, false
	}
	if ip, e := netip.ParseAddr(host); e == nil {
		return ip.String(), port, unicast(ip) && strings.HasPrefix(value, "[") == ip.Is6()
	}
	labels := strings.Split(host, ".")
	if len(host) > 253 || strings.HasPrefix(value, "[") || len(labels) < 2 {
		return "", 0, false
	}
	for _, label := range labels {
		if !labelPattern.MatchString(label) {
			return "", 0, false
		}
	}
	// Numeric-only suffixes often denote a malformed IP literal.
	if strings.Trim(labels[len(labels)-1], "0123456789") == "" {
		return "", 0, false
	}
	return strings.ToLower(host), port, true
}

func key(text string) []byte {
	if len(text) != 44 {
		return nil
	}
	raw, err := base64.StdEncoding.Strict().DecodeString(text)
	if err != nil || len(raw) != 32 || bytes.Equal(raw, make([]byte, 32)) {
		return nil
	}
	return raw
}

func validKeys(private, public, psk string) bool {
	if private == public {
		return false
	}
	local, err := ecdh.X25519().NewPrivateKey(key(private))
	if err != nil {
		return false
	}
	localPublic := local.PublicKey()
	// Neither public key can serve as a shared secret. The client's public
	// key is derived locally and does not appear in the configuration.
	if psk != "" {
		secret := key(psk)
		defer clear(secret)
		if secret == nil || psk == private || psk == public || bytes.Equal(secret, localPublic.Bytes()) {
			return false
		}
	}
	remote, err := ecdh.X25519().NewPublicKey(key(public))
	if err != nil || remote.Equal(localPublic) {
		return false
	}
	// Reject low-order public keys. No handshake or network I/O occurs.
	_, err = local.ECDH(remote)
	return err == nil
}
