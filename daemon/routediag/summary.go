// Package routediag reduces sing-box tracker data to anonymous route counts.
package routediag

import (
	"net/netip"
	"sort"
	"strings"

	"velum/daemon/geodata"
)

// Kind accepts one selector as rendered by sing-box 1.12.12. Only a
// catalogued rule-set ID may be returned verbatim. A list of IDs does not
// identify which set matched.
func Kind(selector string) string {
	key, value, ok := strings.Cut(selector, "=")
	if !ok || value == "" || strings.ContainsAny(value, " \t\r\n=") {
		return "unknown"
	}
	switch key {
	case "rule_set":
		if entry, ok := geodata.Lookup(value); ok {
			return entry.ID
		}
	case "domain":
		return "domainExact"
	case "domain_suffix":
		return "domain"
	case "port", "port_range":
		return "port"
	case "ip_cidr":
		// The profile compiler encodes single addresses as host prefixes.
		// An explicit /32 or /128 is indistinguishable and matches one IP too.
		if prefix, err := netip.ParsePrefix(value); err == nil {
			if prefix.IsSingleIP() {
				return "ip"
			}
			return "cidr"
		}
	case "network", "protocol":
		return "protocol"
	}
	return "unknown"
}

type Group struct {
	Kind   string `json:"kind"`
	Action string `json:"action"`
	Count  int    `json:"count"`
}

type Counts map[[2]string]int

func (counts Counts) Add(kind string, chain []string) {
	// Rule text describes the requested action. Only a single known
	// tracker tag identifies a path, even for the default rule.
	action := "unknown"
	if len(chain) == 1 && (chain[0] == "direct" || chain[0] == "proxy") {
		action = chain[0]
	}
	counts[[2]string{kind, action}]++
}

func (counts Counts) Entries() []Group {
	groups := make([]Group, 0, len(counts))
	for k, n := range counts {
		groups = append(groups, Group{k[0], k[1], n})
	}
	sort.Slice(groups, func(i, j int) bool {
		a, b := groups[i], groups[j]
		if a.Kind == b.Kind {
			return a.Action < b.Action
		}
		return a.Kind < b.Kind
	})
	return groups
}
