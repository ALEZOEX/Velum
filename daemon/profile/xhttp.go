package profile

import (
	"cmp"
	"crypto/rand"
	"encoding/hex"
	"errors"
	"net/netip"
	"net/url"
	"slices"
	"strings"
)

// XHTTPProfile keeps the original server name independent of the address
// selected by the platform and the optional HTTP Host override.
type XHTTPProfile struct {
	Server     string
	Port       int
	uuid       string
	serverName string
	query      url.Values
	tuning     vlessTuning
}

// Network follows Xray splithttp.decideHTTPVersion. Only TLS with the
// single ALPN h3 uses QUIC. Reality always uses HTTP/2.
func (p *XHTTPProfile) Network() string {
	if p.query.Get("security") == "tls" && p.query.Get("alpn") == "h3" {
		return "udp"
	}
	return "tcp"
}

func xhttpTransport(kind string) bool {
	return kind == "xhttp" || kind == "splithttp"
}

// IsXHTTP selects the transport parser. ParseXHTTP validates the full link.
func IsXHTTP(raw string) bool {
	u, err := url.Parse(vlessEndpoint(raw))
	return err == nil && xhttpTransport(u.Query().Get("type"))
}

// ParseXHTTP validates a VLESS link without DNS, sockets or a running core.
func ParseXHTTP(raw string) (*XHTTPProfile, error) {
	if len(raw) > maxLinkBytes {
		return nil, errors.New("Ссылка слишком длинная")
	}
	u, err := url.Parse(vlessEndpoint(raw))
	if err != nil || u.Scheme != "vless" {
		return nil, errors.New("XHTTP поддерживается для VLESS-ссылок")
	}
	q, err := url.ParseQuery(u.RawQuery)
	if err != nil || len(q["type"]) != 1 || !xhttpTransport(q.Get("type")) {
		return nil, errors.New("Некорректные параметры XHTTP")
	}
	// Reuse the VLESS credential, TLS and parameter checks. The temporary
	// TCP link is never used for a connection or returned to the caller.
	validation := u.Query()
	tuning, err := takeVLESSTuning(validation)
	if err != nil {
		return nil, err
	}
	validation.Set("type", "tcp")
	u.RawQuery = validation.Encode()
	out, err := Outbound(u.String())
	if err != nil {
		return nil, err
	}
	switch q.Get("mode") {
	case "", "auto", "packet-up", "stream-up", "stream-one":
	default:
		return nil, errors.New("Неизвестный режим XHTTP")
	}
	if q.Get("flow") != "" {
		return nil, errors.New("XHTTP не использует XTLS Vision flow; проверьте ссылку провайдера")
	}
	// Use the very same TLS identity that the native parser validated.
	tls, _ := out["tls"].(map[string]any)
	server := out["server"].(string)
	name, _ := tls["server_name"].(string)
	name = cmp.Or(name, server)
	alpn, _ := tls["alpn"].([]string)
	switch q.Get("security") {
	case "reality":
		// Xray's XHTTP dialer always uses HTTP/2 with Reality. Its
		// realitySettings cannot override the fingerprint's ALPN list.
		if len(alpn) > 0 && !slices.Contains(alpn, "h2") {
			return nil, errors.New("Для XHTTP с Reality список ALPN должен включать h2")
		}
	case "tls":
		// Xray treats fromMitm as a placeholder, not a literal TLS name.
		if strings.EqualFold(name, "fromMitm") {
			return nil, errors.New("XHTTP требует явное имя SNI вместо fromMitm")
		}
		for _, protocol := range alpn {
			if strings.EqualFold(protocol, "fromMitm") {
				return nil, errors.New("XHTTP не поддерживает значение fromMitm в ALPN")
			}
		}
	}
	return &XHTTPProfile{
		Server: server, Port: out["server_port"].(int),
		uuid: out["uuid"].(string), query: q, serverName: name, tuning: tuning,
	}, nil
}

func (p *XHTTPProfile) streamSettings(interfaceName string) map[string]any {
	q := p.query
	mode := q.Get("mode")
	if mode == "" {
		mode = "auto"
	}
	path := q.Get("path")
	if path == "" {
		path = "/"
	}
	security := q.Get("security")
	if security == "" {
		security = "none"
	}
	xhttp := map[string]any{"path": path, "host": q.Get("host"), "mode": mode}
	opts := p.tuning
	if opts.xPaddingBytes != "" {
		xhttp["xPaddingBytes"] = opts.xPaddingBytes
	}
	xmux := map[string]any{}
	if opts.xmuxHKeepAlivePeriod != 0 {
		xmux["hKeepAlivePeriod"] = opts.xmuxHKeepAlivePeriod
	}
	if opts.xmuxHMaxReusableSecs != "" {
		xmux["hMaxReusableSecs"] = opts.xmuxHMaxReusableSecs
	}
	if opts.xmuxMaxConnections != 0 {
		xmux["maxConnections"] = opts.xmuxMaxConnections
	}
	if len(xmux) != 0 {
		xhttp["xmux"] = xmux
	}
	stream := map[string]any{
		"network": "xhttp", "security": security, "xhttpSettings": xhttp,
	}
	sockopt := map[string]any{}
	if interfaceName != "" {
		sockopt["interface"] = interfaceName
	}
	if opts.tcpKeepAliveIdle != 0 {
		sockopt["tcpKeepAliveIdle"] = opts.tcpKeepAliveIdle
	}
	if opts.tcpKeepAliveInterval != 0 {
		sockopt["tcpKeepAliveInterval"] = opts.tcpKeepAliveInterval
	}
	if len(sockopt) != 0 {
		stream["sockopt"] = sockopt
	}
	if security == "reality" {
		fp := q.Get("fp")
		if fp == "" {
			fp = "chrome"
		}
		stream["realitySettings"] = map[string]any{
			"serverName": p.serverName, "fingerprint": fp, "publicKey": q.Get("pbk"), "shortId": q.Get("sid"),
		}
	} else if security == "tls" {
		tls := map[string]any{"serverName": p.serverName}
		if q.Get("fp") != "" {
			tls["fingerprint"] = q.Get("fp")
		}
		if q.Get("alpn") != "" {
			tls["alpn"] = strings.Split(q.Get("alpn"), ",")
		}
		stream["tlsSettings"] = tls
	}
	return stream
}

const (
	bridgeUser = "velum"
	bridgeHost = "127.0.0.1"
)

// NewBridgePassword generates a fresh secret for a single bridge.
func NewBridgePassword() (string, error) {
	var b [32]byte
	if _, err := rand.Read(b[:]); err != nil {
		return "", err
	}
	return hex.EncodeToString(b[:]), nil
}

// BridgeOutbound builds the matching sing-box SOCKS5 client. The caller
// applies any local binding required by the platform.
func BridgeOutbound(port int, password string) map[string]any {
	return map[string]any{
		"type": "socks", "tag": "proxy", "version": "5",
		"server": bridgeHost, "server_port": port, "username": bridgeUser, "password": password,
	}
}

func (p *XHTTPProfile) config(server string, port int, password, interfaceName, logLevel string) map[string]any {
	inbound := map[string]any{
		"tag": "velum-bridge", "listen": bridgeHost, "port": port, "protocol": "socks",
		"settings": map[string]any{
			"auth": "password", "udp": true,
			"accounts": []any{map[string]any{"user": bridgeUser, "pass": password}},
		},
	}
	// Xray's VLESS outbound selects XUDP internally for eligible traffic.
	// It has no packetEncoding setting to forward from the link.
	peer := map[string]any{
		"address": server, "port": p.Port,
		"users": []any{map[string]any{"id": p.uuid, "encryption": "none"}},
	}
	outbound := map[string]any{
		"tag": "proxy", "protocol": "vless",
		"settings":       map[string]any{"vnext": []any{peer}},
		"streamSettings": p.streamSettings(interfaceName),
	}
	return map[string]any{
		"log":      map[string]any{"loglevel": logLevel},
		"inbounds": []any{inbound}, "outbounds": []any{outbound},
	}
}

// DesktopConfig preserves the desktop resolver fallback for callers without
// a prepared endpoint. A valid pin always bypasses system DNS.
func (p *XHTTPProfile) DesktopConfig(pin netip.Addr, bridgePort int, password, interfaceName string) (map[string]any, error) {
	if bridgePort < 1 || bridgePort > 65535 || password == "" {
		return nil, errors.New("Некорректные параметры локального прокси Xray")
	}
	server := pin.String()
	if !pin.IsValid() {
		out := map[string]any{"server": p.Server}
		if err := ResolveEndpoint(out); err != nil {
			return nil, err
		}
		server = out["server"].(string)
	}
	return p.config(server, bridgePort, password, interfaceName, "warning"), nil
}

// AndroidConfig returns the Xray config and its matching sing-box outbound.
// The caller owns the loopback port and supplies the IP obtained on Android's
// physical Network. No platform DNS or desktop interface binding is used here.
func (p *XHTTPProfile) AndroidConfig(pin netip.Addr, bridgePort int) (xray, socks map[string]any, err error) {
	if bridgePort < 1 || bridgePort > 65535 {
		return nil, nil, errors.New("Некорректный порт локального прокси Xray")
	}
	ip := pin.Unmap()
	if !ip.IsValid() || pin.Zone() != "" || ip.IsUnspecified() || ip.IsMulticast() ||
		netip.MustParsePrefix("172.28.0.0/30").Contains(ip) ||
		netip.MustParsePrefix("fdfe:7665:6c75::/126").Contains(ip) {
		return nil, nil, errors.New("Недопустимый IP сервера XHTTP")
	}
	if literal, e := netip.ParseAddr(p.Server); e == nil && (literal.Zone() != "" || literal.Unmap() != ip) {
		return nil, nil, errors.New("IP сервера XHTTP не совпадает с адресом профиля")
	}
	password, err := NewBridgePassword()
	if err != nil {
		return nil, nil, err
	}
	return p.config(ip.String(), bridgePort, password, "", "none"), BridgeOutbound(bridgePort, password), nil
}
