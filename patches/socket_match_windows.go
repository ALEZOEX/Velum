//go:build windows

package process

import (
	"net/netip"
	"os"
)

type socketRow struct {
	local, remote netip.AddrPort
	pid           uint32
}

func validSocketEndpoint(endpoint netip.AddrPort) bool {
	addr := endpoint.Addr()
	if !endpoint.IsValid() || endpoint.Port() == 0 || addr.IsUnspecified() {
		return false
	}
	return !addr.Is6() || !addr.IsLinkLocalUnicast() || addr.Zone() != ""
}

func matchSocketPID(network string, source, destination netip.AddrPort, rows []socketRow) (uint32, error) {
	source = netip.AddrPortFrom(source.Addr().Unmap(), source.Port())
	if !validSocketEndpoint(source) {
		return 0, os.ErrInvalid
	}
	switch network {
	case "tcp":
		destination = netip.AddrPortFrom(destination.Addr().Unmap(), destination.Port())
		if !validSocketEndpoint(destination) || source.Addr().BitLen() != destination.Addr().BitLen() {
			return 0, os.ErrInvalid
		}
	case "udp":
	default:
		return 0, os.ErrInvalid
	}

	var owner uint32
	var confirmed bool
	for _, row := range rows {
		if row.local.Port() != source.Port() {
			continue
		}
		if network == "tcp" && (row.remote.Port() != destination.Port() || row.remote.Addr().Unmap() != destination.Addr()) {
			continue
		}
		local := row.local.Addr().Unmap()
		if local != source.Addr() && local.WithZone("") == source.Addr().WithZone("") {
			return 0, os.ErrInvalid
		}
		if network == "tcp" {
			if local != source.Addr() {
				continue
			}
		} else {
			// A dual-stack IPv6 wildcard may also own IPv4 traffic.
			wildcard := local.IsUnspecified() && (local.Is6() || source.Addr().Is4())
			if local != source.Addr() && !wildcard {
				continue
			}
		}
		if row.pid == 0 || row.pid == 4 || (owner != 0 && owner != row.pid) {
			return 0, os.ErrInvalid
		}
		owner = row.pid
		// The UDP table omits IPV6_V6ONLY. A wildcard IPv6 binding can
		// contradict an IPv4 owner, but cannot prove one by itself.
		if local.BitLen() == source.Addr().BitLen() {
			confirmed = true
		}
	}
	if !confirmed {
		return 0, os.ErrNotExist
	}
	return owner, nil
}
