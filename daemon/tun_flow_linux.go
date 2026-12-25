package main

import (
	"encoding/json"
	"errors"
	"net/netip"
	"sort"
	"strconv"
	"strings"

	"golang.org/x/sys/unix"
)

type tunFlow struct {
	protocol    byte
	first, last uint16
}

// Only the simple selectors emitted by the profile compiler qualify. In
// particular, never turn a conditional CIDR into a protocol-wide exception.
func tunDirectFlows(cfg map[string]any) ([]tunFlow, error) {
	route, _ := cfg["route"].(map[string]any)
	rules, _ := route["rules"].([]any)
	var flows []tunFlow
	for _, raw := range rules {
		r, _ := raw.(map[string]any)
		if len(r) != 3 || r["action"] != "route" || r["outbound"] != "direct" || r["ip_cidr"] != nil {
			continue
		}
		var first, last uint16
		switch {
		case r["network"] == "tcp" || r["protocol"] == "http" || r["protocol"] == "tls":
			flows = append(flows, tunFlow{protocol: unix.IPPROTO_TCP})
			continue
		case r["network"] == "udp" || r["protocol"] == "quic" || r["protocol"] == "stun":
			flows = append(flows, tunFlow{protocol: unix.IPPROTO_UDP})
			continue
		case r["protocol"] == "bittorrent":
			// The BitTorrent sniffer supports both transports.
		case r["port"] != nil:
			// The guardian reads a JSON config. Validate both the generated
			// []uint16 and its decoded []any form without truncating values.
			b, err := json.Marshal(r["port"])
			var ports []uint16
			if err != nil || json.Unmarshal(b, &ports) != nil || len(ports) != 1 || ports[0] == 0 {
				return nil, errors.New("invalid direct destination port")
			}
			first, last = ports[0], ports[0]
		case r["port_range"] != nil:
			values, err := tunStrings(r["port_range"])
			if err != nil || len(values) != 1 {
				return nil, errors.New("invalid direct port range")
			}
			left, right, _ := strings.Cut(values[0], ":")
			start, e1 := strconv.ParseUint(left, 10, 16)
			end, e2 := strconv.ParseUint(right, 10, 16)
			if e1 != nil || e2 != nil || start == 0 || end < start {
				return nil, errors.New("invalid direct port range")
			}
			first, last = uint16(start), uint16(end)
		default:
			match := false
			for _, key := range []string{"process_name", "process_path", "domain", "domain_suffix", "rule_set"} {
				values, err := tunStrings(r[key])
				if err != nil || len(values) != 1 || values[0] == "" {
					continue
				}
				if key == "rule_set" && !strings.HasPrefix(values[0], "geoip:") && !strings.HasPrefix(values[0], "geosite:") {
					continue
				}
				match = true
			}
			if !match {
				continue
			}
		}
		flows = append(flows, tunFlow{unix.IPPROTO_TCP, first, last}, tunFlow{unix.IPPROTO_UDP, first, last})
	}

	// Merge duplicates and overlapping port ranges per transport. A pair
	// with no port selector already covers every port for that transport.
	sort.Slice(flows, func(i, j int) bool {
		if flows[i].protocol != flows[j].protocol {
			return flows[i].protocol < flows[j].protocol
		}
		return flows[i].first < flows[j].first
	})
	merged := flows[:0]
	for _, f := range flows {
		if n := len(merged); n > 0 && merged[n-1].protocol == f.protocol {
			prev := &merged[n-1]
			if prev.first == 0 {
				continue
			}
			if int(f.first) <= int(prev.last)+1 {
				prev.last = max(prev.last, f.last)
				continue
			}
		}
		merged = append(merged, f)
	}
	return merged, nil
}

// Strict IPv4 reverse path checks for local replies use iif lo, UID 0
// and the physical source chosen by the outbound. Keep the application
// lookup in the TUN unless root explicitly binds that source. The kernel
// cannot distinguish that case from the core by process name or domain.
func tunDirectFlowRules(cfg map[string]any, sources []netip.Addr, mark uint32) ([]tunObject, error) {
	flows, err := tunDirectFlows(cfg)
	if err != nil {
		return nil, err
	}
	var objects []tunObject
	seen := map[netip.Addr]bool{}
	for _, src := range sources {
		src = src.Unmap()
		if !src.Is4() || !src.IsGlobalUnicast() || seen[src] {
			continue
		}
		seen[src] = true
		for _, f := range flows {
			for _, action := range []int{unix.FR_ACT_TO_TBL, unix.FR_ACT_UNREACHABLE} {
				table := 0
				if action == unix.FR_ACT_TO_TBL {
					table = unix.RT_TABLE_MAIN
				}
				o := tunRule(unix.AF_INET, linuxTUNRuleStart, table, action, mark)
				o = tunPrefix(o, netip.PrefixFrom(src, 32), true)
				o = tunSetAttr(o, unix.FRA_UID_RANGE, make([]byte, 8))
				o = tunSetAttr(o, unix.FRA_IIFNAME, []byte("lo\x00"))
				o = tunSetAttr(o, unix.FRA_IP_PROTO, []byte{f.protocol})
				if f.first != 0 {
					port := make([]byte, 4)
					tunEndian.PutUint16(port, f.first)
					tunEndian.PutUint16(port[2:], f.last)
					o = tunSetAttr(o, unix.FRA_DPORT_RANGE, port)
				}
				objects = append(objects, o)
			}
		}
	}
	return objects, nil
}
