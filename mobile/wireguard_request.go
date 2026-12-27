package main

import (
	"bytes"
	"encoding/json"
	"strings"

	"velum/daemon/wireguardprofile"
)

// JSONObject uses exact names for app scope and Builder options. Go's struct
// decoder also accepts case aliases and merges repeated objects. A request
// containing a WireGuard URI must give both readers the same single policy,
// even if a later URI makes the decoded Go struct look like another protocol.
func validWireGuardRequest(body []byte) bool {
	if !bytes.Contains(body, []byte(wireguardprofile.Scheme)) && !bytes.ContainsRune(body, '\\') {
		return true // No literal or JSON-escaped WireGuard scheme.
	}
	var wireGuard bool
	var settings json.RawMessage
	valid := uniqueFields(body, func(key string, value json.RawMessage) bool {
		if strings.EqualFold(key, "uri") {
			var uri string
			if json.Unmarshal(value, &uri) == nil && strings.HasPrefix(uri, wireguardprofile.Scheme) {
				wireGuard = true
			}
		}
		if key == "settings" {
			settings = value
		}
		return key == "uri" || key == "settings" || key == "exclusions"
	})
	if !wireGuard {
		return true
	}
	return valid && uniqueFields(settings, func(key string, value json.RawMessage) bool {
		switch key {
		case "mode", "mtu", "ipv6", "dns", "directDns", "geoRevision", "routeMode", "fragment", "reconnect", "proxyPort", "interface":
			return true
		case "rules":
			var rules []json.RawMessage
			if json.Unmarshal(value, &rules) != nil {
				return false
			}
			for _, rule := range rules {
				if !uniqueFields(rule, func(name string, _ json.RawMessage) bool {
					return name == "type" || name == "value" || name == "action"
				}) {
					return false
				}
			}
			return true
		}
		return false
	})
}

// Visit every key, including duplicates, to detect a shadowed URI. The
// complete body has already passed json.Unmarshal into the typed request.
func uniqueFields(data []byte, visit func(string, json.RawMessage) bool) bool {
	d := json.NewDecoder(bytes.NewReader(data))
	if start, err := d.Token(); err != nil || start != json.Delim('{') {
		return false
	}
	valid := true
	seen := make(map[string]bool)
	for d.More() {
		token, err := d.Token()
		key, ok := token.(string)
		var value json.RawMessage
		if err != nil || !ok || d.Decode(&value) != nil {
			return false
		}
		if !visit(key, value) || seen[key] {
			valid = false
			continue
		}
		seen[key] = true
	}
	return valid
}
