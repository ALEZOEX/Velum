//go:build android || velum_overlay

package main

import (
	"context"

	"github.com/sagernet/sing-box/adapter"
	"github.com/sagernet/sing-box/experimental/clashapi/trafficontrol"
	"github.com/sagernet/sing-box/experimental/libbox"
)

type session struct {
	box         *libbox.BoxService
	platform    *androidPlatform
	bridge      *xhttpBridge
	routes      *trafficontrol.Manager
	lifetime    context.Context
	proxy       adapter.Outbound
	probeSocket bool
}

// Access is serialized by the VPN executor and engine.Lock.
type sessions struct {
	candidate, active *session
}

func closeSession(slot **session) {
	if *slot != nil {
		(*slot).platform.closed.Store(true)
		_ = (*slot).box.Close()
		(*slot).bridge.close()
		*slot = nil
	}
}

func (s *sessions) start(fd int32) bool {
	if s.candidate == nil || fd < 0 {
		return false
	}
	closeSession(&s.active)
	next := s.candidate
	s.candidate = nil
	next.platform.fd = fd
	next.bridge.activate(next.platform.protectSocket)
	if err := next.box.Start(); err != nil {
		closeSession(&next)
		return false
	}
	s.active = next
	return true
}

func (s *sessions) close(all bool) {
	closeSession(&s.candidate)
	if all {
		closeSession(&s.active)
	}
}
