//go:build android || velum_overlay

package main

import (
	"context"
	"encoding/json"
	"errors"
	"sync/atomic"

	"github.com/sagernet/sing-box/adapter"
	C "github.com/sagernet/sing-box/constant"
	"github.com/sagernet/sing-box/experimental"
	"github.com/sagernet/sing-box/experimental/clashapi"
	"github.com/sagernet/sing-box/experimental/clashapi/trafficontrol"
	"github.com/sagernet/sing-box/experimental/libbox"
	"github.com/sagernet/sing-box/log"
	"github.com/sagernet/sing-box/option"
	"github.com/sagernet/sing/service"
	"velum/daemon/routediag"
)

// libbox v1.12.12 creates a tracker for every service with a platform
// log writer, even with logging disabled. Keep its manager alongside that
// service, without starting a command server or an external controller.
type routeCapture struct {
	manager atomic.Pointer[trafficontrol.Manager]
	ctx     context.Context
}

var preparingRoutes atomic.Pointer[routeCapture]

func init() {
	experimental.RegisterClashServerConstructor(func(ctx context.Context, logger log.ObservableFactory, opts option.ClashAPIOptions) (adapter.ClashServer, error) {
		if opts.ExternalController != "" {
			return nil, errors.New("Android does not expose a route controller")
		}
		server, err := clashapi.NewServer(ctx, logger, opts)
		if capture := preparingRoutes.Load(); capture != nil && err == nil {
			if s, ok := server.(*clashapi.Server); ok {
				capture.ctx = ctx
				capture.manager.Store(s.TrafficManager())
			}
		}
		return server, err
	})
}

func newMobileService(cfg string, p *androidPlatform) (*libbox.BoxService, *trafficontrol.Manager, error) {
	s, err := newProxySession(cfg, p, nil)
	if err != nil {
		return nil, nil, err
	}
	return s.box, s.routes, nil
}

// NewService calls the constructor synchronously on the serial VPN executor.
// The service context is cancelled by BoxService.Close. Take the tagged
// outbound once while creating this session, never from a global default.
func newProxySession(cfg string, p *androidPlatform, bridge *xhttpBridge) (*session, error) {
	var capture routeCapture
	preparingRoutes.Store(&capture)
	defer preparingRoutes.Store(nil)
	box, err := libbox.NewService(cfg, p)
	if err != nil {
		return nil, err
	}
	s := &session{box: box, platform: p, bridge: bridge, routes: capture.manager.Load(), lifetime: capture.ctx}
	if capture.ctx != nil {
		if manager := service.FromContext[adapter.OutboundManager](capture.ctx); manager != nil {
			if proxy, found := manager.Outbound("proxy"); found {
				s.proxy = proxy
				s.probeSocket = dedicatedCheckSocket(cfg)
			}
		}
	}
	return s, nil
}

func mobileRouteKind(rule adapter.Rule) string {
	if rule == nil {
		return "final"
	}
	return routediag.Kind(rule.String())
}

// Only the fixed diagnostic vocabulary crosses JNI. Never marshal a tracker:
// its normal JSON form includes destinations, process names and rule values.
func mobileRoutes(manager *trafficontrol.Manager) []byte {
	if manager == nil {
		return nil
	}
	counts := make(routediag.Counts)
	for _, entry := range manager.Connections() {
		if entry.OutboundType == C.TypeDNS {
			continue
		}
		counts.Add(mobileRouteKind(entry.Rule), entry.Chain)
	}
	result, _ := json.Marshal(map[string]any{"entries": counts.Entries()})
	return result
}
