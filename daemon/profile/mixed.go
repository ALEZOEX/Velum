package profile

import (
	"maps"
	"strings"
)

// ProtectMixedNames runs after exclusions have been appended. Only desktop
// has a mixed inbound. A CONNECT or SOCKS client can supply a domain instead
// of the destination IP that an ordinary TUN flow already carries.
func ProtectMixedNames(cfg map[string]any) {
	route := cfg["route"].(map[string]any)
	rules := route["rules"].([]any)
	first := -1
	hasBlock, needCheck := false, false
	for i, raw := range rules {
		r := raw.(map[string]any)
		if addressSelector(r) && r["outbound"] != "direct" {
			if first < 0 {
				first = i
			}
			hasBlock = hasBlock || r["action"] == "reject"
		} else if first >= 0 && r["outbound"] == "direct" && !addressSelector(r) {
			needCheck = true
		}
	}
	if !hasBlock && !needCheck {
		return
	}
	// A direct-DNS cache hit must not satisfy the remote safety lookup.
	cfg["dns"].(map[string]any)["independent_cache"] = true
	local := map[string]any{"inbound": "local"}
	unknown := map[string]any{"ip_cidr": []string{"0.0.0.0/0", "::/0"}, "invert": true}
	named := map[string]any{
		"type": "logical", "mode": "or", "invert": true,
		"rules": []any{map[string]any{"ip_version": 4}, map[string]any{"ip_version": 6}},
	}
	match := func(conditions ...any) map[string]any {
		return map[string]any{"type": "logical", "mode": "and", "rules": conditions}
	}
	// Follow non-address selectors in order. A rejected name must not trigger DNS.
	// Once resolved, 'unknown' no longer matches. An empty answer fails closed.
	var lookups, replay []any
	resolve := func(conditions ...any) {
		lookup := match(conditions...)
		lookup["action"], lookup["server"] = "resolve", "remote"
		empty := match(conditions...)
		empty["action"] = "reject"
		lookups = append(lookups, lookup, empty)
	}
	for _, raw := range rules[first:] {
		r := raw.(map[string]any)
		// A TUN-only process guard cannot match the local inbound.
		if conditions, ok := r["rules"].([]any); ok && len(conditions) > 0 {
			firstCondition, _ := conditions[0].(map[string]any)
			if firstCondition["inbound"] == "tun" && r["mode"] == "and" && r["invert"] != true {
				continue
			}
		}
		address := addressSelector(r)
		// sing-box tests whether ANY returned address matches. A direct IP
		// rule must never authorize the other addresses in a mixed answer.
		if address && r["outbound"] == "direct" {
			continue
		}
		selector := maps.Clone(r)
		delete(selector, "action")
		delete(selector, "outbound")
		if !address {
			if r["action"] == "reject" {
				reject := match(local, unknown, selector)
				reject["action"] = "reject"
				lookups = append(lookups, reject)
			} else {
				resolve(local, unknown, selector)
			}
		}
		check := match(local, named, selector)
		check["action"] = r["action"]
		if outbound, ok := r["outbound"]; ok {
			check["outbound"] = outbound
		}
		replay = append(replay, check)
	}
	if hasBlock {
		resolve(local, unknown)
	}
	fallback := match(local, named)
	fallback["action"], fallback["outbound"] = "route", "proxy"
	ordered := append([]any{}, rules[:first]...)
	ordered = append(ordered, lookups...)
	ordered = append(ordered, replay...)
	ordered = append(ordered, fallback)
	route["rules"] = append(ordered, rules[first:]...)
}

func addressSelector(r map[string]any) bool {
	ids, _ := r["rule_set"].([]string)
	return r["ip_cidr"] != nil || len(ids) == 1 && strings.HasPrefix(ids[0], "geoip:")
}
