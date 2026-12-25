//go:build android || velum_overlay

package main

import (
	"context"
	"encoding/json"
	"errors"
	"sort"
	"strings"
	"sync/atomic"

	"github.com/sagernet/sing-box/adapter"
	C "github.com/sagernet/sing-box/constant"
	"github.com/sagernet/sing-box/experimental"
	"github.com/sagernet/sing-box/experimental/clashapi"
	"github.com/sagernet/sing-box/experimental/clashapi/trafficontrol"
	"github.com/sagernet/sing-box/experimental/libbox"
	"github.com/sagernet/sing-box/log"
	"github.com/sagernet/sing-box/option"
	"velum/daemon/geodata"
)

// libbox v1.12.12 creates a tracker for every service with a platform
// log writer, even with logging disabled. Keep its manager alongside that
// service, without starting a command server or an external controller.
type routeCapture struct {
	manager atomic.Pointer[trafficontrol.Manager]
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
				capture.manager.Store(s.TrafficManager())
			}
		}
		return server, err
	})
}

// NewService calls the constructor synchronously. All Android preparations
// and config checks run under engine.Lock. A failed candidate never replaces
// the tracker of a running session.
func newMobileService(cfg string, p *androidPlatform) (*libbox.BoxService, *trafficontrol.Manager, error) {
	var capture routeCapture
	preparingRoutes.Store(&capture)
	defer preparingRoutes.Store(nil)
	box, err := libbox.NewService(cfg, p)
	if err != nil {
		return nil, nil, err
	}
	return box, capture.manager.Load(), nil
}

func mobileRouteKind(rule adapter.Rule) string {
	if rule == nil {
		return "final"
	}
	key, value, _ := strings.Cut(rule.String(), "=")
	switch key {
	case "rule_set":
		if _, ok := geodata.Lookup(value); ok {
			return value
		}
	case "domain":
		return "domainExact"
	case "domain_suffix":
		return "domain"
	case "port", "port_range":
		return "port"
	case "ip_cidr":
		return "cidr"
	case "network", "protocol":
		return "protocol"
	}
	return "unknown"
}

type routeGroup struct {
	Kind   string `json:"kind"`
	Action string `json:"action"`
	Count  int    `json:"count"`
}

// Only the fixed vocabulary below crosses JNI. Never marshal a tracker:
// its normal JSON form includes destinations, process names and rule values.
func mobileRoutes(manager *trafficontrol.Manager) []byte {
	if manager == nil {
		return nil
	}
	counts := make(map[[2]string]int)
	for _, entry := range manager.Connections() {
		if entry.OutboundType == C.TypeDNS {
			continue
		}
		action := "unknown"
		if len(entry.Chain) == 1 && (entry.Chain[0] == "direct" || entry.Chain[0] == "proxy") {
			action = entry.Chain[0]
		}
		counts[[2]string{mobileRouteKind(entry.Rule), action}]++
	}
	entries := make([]routeGroup, 0, len(counts))
	for k, n := range counts {
		entries = append(entries, routeGroup{k[0], k[1], n})
	}
	sort.Slice(entries, func(i, j int) bool {
		a, b := entries[i], entries[j]
		if a.Kind == b.Kind {
			return a.Action < b.Action
		}
		return a.Kind < b.Kind
	})
	result, _ := json.Marshal(map[string]any{"entries": entries})
	return result
}
