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

// Unmap drops the zone of mapped IPv4 addresses, and IsUnspecified
// compares the zone too. Neither kind of address can prove a scoped owner.
func invalidSocketScope(addr netip.Addr) bool {
	return addr.Zone() != "" && (addr.Is4In6() || addr.WithZone("").IsUnspecified())
}

func normalizeSocketEndpoint(endpoint netip.AddrPort) netip.AddrPort {
	addr := endpoint.Addr().Unmap()
	if !endpoint.IsValid() || endpoint.Port() == 0 || invalidSocketScope(endpoint.Addr()) || addr.IsUnspecified() {
		return netip.AddrPort{}
	}
	if addr.Is6() && addr.IsLinkLocalUnicast() && addr.Zone() == "" {
		return netip.AddrPort{}
	}
	return netip.AddrPortFrom(addr, endpoint.Port())
}

func matchSocketPID(network string, source, destination netip.AddrPort, rows []socketRow) (uint32, error) {
	source = normalizeSocketEndpoint(source)
	if !source.IsValid() {
		return 0, os.ErrInvalid
	}
	switch network {
	case "tcp":
		destination = normalizeSocketEndpoint(destination)
		if !destination.IsValid() || source.Addr().BitLen() != destination.Addr().BitLen() {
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
			if invalidSocketScope(row.remote.Addr()) {
				return 0, os.ErrInvalid
			}
		} else {
			// A dual-stack IPv6 wildcard may also own IPv4 traffic.
			wildcard := local.WithZone("").IsUnspecified() && (local.Is6() || source.Addr().Is4())
			if local != source.Addr() && !wildcard {
				continue
			}
		}
		// A scoped wildcard may conflict with an exact owner but cannot
		// prove ownership. Reject it even if its PID matches.
		if invalidSocketScope(row.local.Addr()) {
			return 0, os.ErrInvalid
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
