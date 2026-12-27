//go:build android || velum_overlay

package main

import (
	"bufio"
	"context"
	"crypto/tls"
	"crypto/x509"
	"encoding/json"
	"io"
	"net/http"
	"strings"
	"time"

	"github.com/sagernet/sing-box/common/dialer"
	C "github.com/sagernet/sing-box/constant"
	M "github.com/sagernet/sing/common/metadata"
	"velum/daemon/wireguardprofile"
)

const (
	proxyCheckTimeout     = 8 * time.Second
	proxyCheckUnsupported = -1
)

// Only intercept sockets that belong to a single dial. Closing the physical
// connection of a pooled HTTP/2 or gRPC stream would interrupt other users.
func dedicatedCheckSocket(cfg string) bool {
	var options struct {
		Outbounds []struct {
			Type, Tag string
			Transport struct{ Type string }
		}
	}
	if json.Unmarshal([]byte(cfg), &options) != nil {
		return false
	}
	for _, out := range options.Outbounds {
		if out.Tag == "proxy" {
			return out.Type == C.TypeSOCKS || out.Type == C.TypeHTTP ||
				out.Transport.Type == "ws" || out.Transport.Type == "httpupgrade"
		}
	}
	return false
}

// The caller snapshots the active session under the engine lock and releases
// it before calling. Only a duration or a fixed failure code crosses JNI.
func (s *session) checkProxy(ctx context.Context) int {
	return s.measureProxy(ctx, proxyCheckRoots())
}

func (s *session) measureProxy(ctx context.Context, roots *x509.CertPool) int {
	if s == nil || s.lifetime == nil || s.platform.closed.Load() || s.lifetime.Err() != nil ||
		ctx.Err() != nil || s.proxy == nil || s.proxy.Tag() != "proxy" {
		return 0
	}
	ctx, cancel := context.WithTimeout(ctx, proxyCheckTimeout)
	defer cancel()
	defer context.AfterFunc(s.lifetime, cancel)()
	switch s.proxy.Type() {
	case C.TypeSOCKS, C.TypeHTTP, C.TypeVLESS, C.TypeVMess, C.TypeTrojan, C.TypeHysteria2, C.TypeShadowsocks:
		if s.probeSocket {
			ctx = dialer.WithProbeDeadline(ctx)
		}
	default:
		// Includes WireGuard, which requires an IP destination. Never ask
		// a local resolver, use a group, or accept a mislabelled direct.
		return proxyCheckUnsupported
	}

	// Supply the domain to the actual outbound, even if route.final is
	// direct. No HTTP transport, proxy environment or URL redirect can
	// select another dialer or request a second destination.
	start := time.Now()
	conn, err := s.proxy.DialContext(ctx, "tcp", M.Socksaddr{Fqdn: proxyCheckHost, Port: 443})
	if err != nil {
		return 0
	}
	stop := context.AfterFunc(ctx, func() { _ = conn.Close() })
	defer func() {
		if stop() {
			_ = conn.Close()
		}
	}()
	client := tls.Client(conn, &tls.Config{ServerName: proxyCheckHost, RootCAs: roots, MinVersion: tls.VersionTLS12})
	if client.Handshake() != nil {
		return 0
	}
	req, err := http.NewRequestWithContext(ctx, http.MethodHead, "https://"+proxyCheckHost+"/", nil)
	if err != nil {
		return 0
	}
	req.Close = true
	req.Header.Set("User-Agent", "")
	if req.Write(client) != nil {
		return 0
	}
	// HEAD has no response body. Also bound the entire header block,
	// including the status line, before handing it to the HTTP parser.
	res, err := http.ReadResponse(bufio.NewReader(io.LimitReader(client, 16<<10)), req)
	if err != nil {
		return 0
	}
	_ = res.Body.Close()
	if res.StatusCode < 200 || res.StatusCode >= 300 || ctx.Err() != nil ||
		s.platform.closed.Load() || s.lifetime.Err() != nil {
		return 0
	}
	return max(1, int(time.Since(start).Milliseconds()))
}

// Before a VPN exists, run the exact pinned outbound without TUN, DNS,
// route rules or a controller. Preparing this service is serialized with
// normal session preparation. It never occupies the engine's active slot.
func checkCandidateProxy(ctx context.Context, body []byte, address, directory string, p *androidPlatform) int {
	return measureCandidateProxy(ctx, body, address, directory, p, proxyCheckRoots())
}

func measureCandidateProxy(ctx context.Context, body []byte, address, directory string, p *androidPlatform, roots *x509.CertPool) int {
	if p == nil || p.fd != -1 || p.protect == nil || p.closed.Load() || ctx.Err() != nil || activeRoute.Load() != nil {
		return 0
	}
	r, err := parseRequest(body)
	if err != nil {
		return 0
	}
	if strings.HasPrefix(r.URI, wireguardprofile.Scheme) {
		return proxyCheckUnsupported
	}
	ctx, cancel := context.WithTimeout(ctx, proxyCheckTimeout)
	defer cancel()
	cfg, bridge, err := prepareParsedSession(ctx, r, address, directory)
	if err != nil {
		return 0
	}
	defer bridge.close()
	if bridge != nil {
		bridge.route.protect = p.protectSocket
		if !activeRoute.CompareAndSwap(nil, &bridge.route) {
			return 0
		}
	}

	var prepared struct{ Outbounds []json.RawMessage }
	if json.Unmarshal([]byte(cfg), &prepared) != nil || len(prepared.Outbounds) == 0 || ctx.Err() != nil {
		return 0
	}
	// BuildConfigForOS always puts the selected proxy first. Keeping its
	// raw JSON preserves Reality, SNI, fragmentation and transport tuning.
	checkCfg := `{"log":{"disabled":true},"route":{"auto_detect_interface":true,"final":"proxy"},"outbounds":[` + string(prepared.Outbounds[0]) + `]}`
	s, err := newProxySession(checkCfg, p, nil)
	if err != nil {
		return 0
	}
	defer closeSession(&s)
	if ctx.Err() != nil || s.box.Start() != nil {
		return 0
	}
	return s.measureProxy(ctx, roots)
}
