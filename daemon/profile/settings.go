package profile

import (
	"bytes"
	"encoding/json"
	"errors"
	"maps"
	"net"
	"net/netip"
	"net/url"
	"path"
	"runtime"
	"strconv"
	"strings"

	"velum/daemon/geodata"
)

// Application-local convention, not an OS reservation. Linux ownership uses
// exact session-tagged objects; preflight still rejects existing conflicts.
const (
	LinuxTUNTable     = 27841
	LinuxTUNRuleStart = 27841
	LinuxTUNRuleEnd   = LinuxTUNRuleStart + 10
)

const maxRouteRules = 500

type RouteRule struct {
	Action string `json:"action"`
	Type   string `json:"type"`
	Value  string `json:"value"`
}
type ConnectionSettings struct {
	sets        map[string]geodata.Set
	Mode        string      `json:"mode,omitempty"`
	MTU         int         `json:"mtu,omitempty"`
	IPv6        *bool       `json:"ipv6,omitempty"`
	DNS         string      `json:"dns,omitempty"`
	DirectDNS   string      `json:"directDns,omitempty"`
	GeoRevision string      `json:"geoRevision,omitempty"`
	RouteMode   string      `json:"routeMode,omitempty"`
	Rules       []RouteRule `json:"rules,omitempty"`
	Fragment    bool        `json:"fragment,omitempty"`
	Reconnect   bool        `json:"reconnect,omitempty"`
	ProxyPort   int         `json:"proxyPort,omitempty"`
	Interface   string      `json:"interface,omitempty"`
}

// ValidGeoSelection checks a syntactically valid connection request after
// typed decoding. encoding/json merges repeated objects, folds field names
// and silently ignores null for strings. None may change the selected catalog
// or the ordered rules that use it. Omission retains legacy defaults.
func ValidGeoSelection(body []byte) bool {
	request := selectionFields(body, "settings")
	if request == nil {
		return false
	}
	if request["settings"] == nil {
		return true
	}
	settings := selectionFields(request["settings"], "geoRevision", "routeMode", "rules")
	if settings == nil {
		return false
	}
	for _, name := range []string{"geoRevision", "routeMode"} {
		if value := settings[name]; value != nil && value[0] != '"' {
			return false
		}
	}
	rules := settings["rules"]
	if rules == nil {
		return true
	}
	d := json.NewDecoder(bytes.NewReader(rules))
	if start, err := d.Token(); err != nil || start != json.Delim('[') {
		return false
	}
	// Walk the array with one decoder, without copying and reparsing each rule.
	for count := 0; d.More(); count++ {
		if count >= maxRouteRules {
			return false
		}
		if start, err := d.Token(); err != nil || start != json.Delim('{') {
			return false
		}
		required := map[string]bool{"type": true, "value": true, "action": true}
		for d.More() {
			key, err := d.Token()
			name, ok := key.(string)
			if err != nil || !ok || !required[name] {
				return false
			}
			delete(required, name)
			value, err := d.Token()
			if _, ok := value.(string); err != nil || !ok {
				return false
			}
		}
		if end, err := d.Token(); err != nil || end != json.Delim('}') || len(required) != 0 {
			return false
		}
	}
	return true
}

// Read each selected field exactly as spelled, at most once.
func selectionFields(body []byte, names ...string) map[string]json.RawMessage {
	d := json.NewDecoder(bytes.NewReader(body))
	if start, err := d.Token(); err != nil || start != json.Delim('{') {
		return nil
	}
	fields := make(map[string]json.RawMessage)
	for d.More() {
		token, err := d.Token()
		key, ok := token.(string)
		var value json.RawMessage
		if err != nil || !ok || d.Decode(&value) != nil {
			return nil
		}
		for _, name := range names {
			if !strings.EqualFold(key, name) {
				continue
			}
			if key != name || fields[key] != nil {
				return nil
			}
			fields[key] = value
			break
		}
	}
	return fields
}

func (s ConnectionSettings) Validate(tunAllowed bool) error {
	if s.Mode != "" && s.Mode != "proxy" && s.Mode != "tun" {
		return errors.New("Неизвестный режим соединения")
	}
	if s.Mode == "tun" && !tunAllowed {
		return errors.New("Для TUN запустите системную службу с --tun; интерфейс не требует root")
	}
	if s.MTU != 0 && (s.MTU < 1280 || s.MTU > 9000) {
		return errors.New("MTU должен быть от 1280 до 9000")
	}
	if s.ProxyPort != 0 && (s.ProxyPort < 1024 || s.ProxyPort > 65535) {
		return errors.New("Порт прокси должен быть от 1024 до 65535")
	}
	if s.RouteMode != "" && s.RouteMode != "global" && s.RouteMode != "rules" {
		return errors.New("Неизвестный режим маршрутизации")
	}
	if !geodata.ValidRevision(s.GeoRevision) {
		return errors.New("Неизвестная версия геобаз")
	}
	if len(s.Rules) > maxRouteRules {
		return errors.New("Не более 500 правил")
	}
	if s.Interface != "" {
		if len(s.Interface) > 64 {
			return errors.New("Некорректное имя интерфейса")
		}
		if _, err := net.InterfaceByName(s.Interface); err != nil {
			return errors.New("Исходящий интерфейс не найден")
		}
	}
	return nil
}

// Mirror the typed single-label selectors in app/lib/route_rules.dart.
// Check before stripping a leading dot to avoid widening ".ru" to a zone.
func allowedSingleLabel(r RouteRule, value string) bool {
	for _, c := range r.Value {
		if c < ' ' || c > '~' {
			return false
		}
	}
	if r.Type == "domainExact" {
		return value == "localhost"
	}
	switch value {
	case "ru", "su", "lan", "local", "moscow", "xn--p1ai", "xn--80adxhks", "xn--p1acf":
		return true
	}
	return false
}

func compileRule(r RouteRule, allowSingleLabel bool) (map[string]any, error) {
	result := map[string]any{"action": "route", "outbound": r.Action}
	if r.Action == "block" {
		result = map[string]any{"action": "reject"}
	} else if r.Action != "direct" && r.Action != "proxy" {
		return nil, errors.New("Правило должно направлять трафик напрямую, в прокси или блокировать")
	}
	value := strings.ToLower(strings.TrimSpace(r.Value))
	if value == "" || len(value) > 1024 {
		return nil, errors.New("Пустое или слишком длинное правило")
	}
	switch r.Type {
	case "geoip", "geosite":
		id, err := geoID(r)
		if err != nil {
			return nil, err
		}
		result["rule_set"] = []string{id}
	case "ip":
		addr, err := netip.ParseAddr(value)
		if err != nil || addr.Zone() != "" {
			return nil, errors.New("Укажите один IPv4 или IPv6 адрес без маски или зоны")
		}
		addr = addr.Unmap()
		result["ip_cidr"] = []string{netip.PrefixFrom(addr, addr.BitLen()).String()}
	case "port":
		first, last, isRange := strings.Cut(value, "-")
		start, err := strconv.ParseUint(first, 10, 16)
		if err != nil || start == 0 {
			return nil, errors.New("Укажите порт назначения от 1 до 65535 или диапазон через дефис")
		}
		if isRange {
			end, err := strconv.ParseUint(last, 10, 16)
			if err != nil || end < start {
				return nil, errors.New("Конец диапазона портов должен быть от начала диапазона до 65535")
			}
			result["port_range"] = []string{strconv.FormatUint(start, 10) + ":" + strconv.FormatUint(end, 10)}
		} else {
			result["port"] = []uint16{uint16(start)}
		}
	case "protocol":
		switch value {
		case "tcp", "udp":
			result["network"] = value
		case "http", "tls", "quic", "bittorrent", "stun":
			result["protocol"] = value
		case "dns":
			return nil, errors.New("DNS обрабатывается до правил маршрутизации. Для выбора DNS используйте доменные правила")
		default:
			return nil, errors.New("Неизвестный протокол маршрутизации")
		}
	case "cidr":
		if _, _, err := net.ParseCIDR(value); err != nil {
			return nil, errors.New("Некорректная CIDR-сеть")
		}
		result["ip_cidr"] = []string{value}
	case "domain", "domainExact":
		single := allowSingleLabel && !strings.Contains(value, ".") && allowedSingleLabel(r, value)
		field := "domain"
		if r.Type == "domain" {
			// Existing Velum profiles have always matched descendants too.
			field = "domain_suffix"
			value = strings.TrimPrefix(value, ".")
		}
		// A numeric suffix can match unrelated IPv4 literals in HTTP Host.
		if strings.Trim(value, "0123456789.") == "" {
			return nil, errors.New("Для адреса используйте правило IP или укажите сеть CIDR в исключениях")
		}
		if len(value) > 253 || (!single && !strings.Contains(value, ".")) {
			return nil, errors.New("Исключение должно быть доменом или CIDR")
		}
		for _, label := range strings.Split(value, ".") {
			if len(label) < 1 || len(label) > 63 || strings.HasPrefix(label, "-") || strings.HasSuffix(label, "-") {
				return nil, errors.New("Некорректный домен")
			}
			for _, c := range label {
				if !(c >= 'a' && c <= 'z' || c >= '0' && c <= '9' || c == '-') {
					return nil, errors.New("Используйте ASCII-домен или punycode")
				}
			}
		}
		result[field] = []string{value}
	case "process":
		value = strings.TrimSpace(r.Value)
		if strings.ContainsAny(value, "\x00\r\n") {
			return nil, errors.New("Некорректное имя процесса")
		}
		if strings.HasPrefix(value, "/") {
			result["process_path"] = []string{value}
		} else {
			result["process_name"] = []string{value}
		}
	default:
		return nil, errors.New("Неизвестный тип правила")
	}
	return result, nil
}
func DNSServer(value, tag, detour string) (map[string]any, error) {
	if value == "" {
		value = "https://1.1.1.1/dns-query"
	}
	if value == "local" {
		if detour == "proxy" {
			return nil, errors.New("Для удалённого DNS выберите HTTPS, TLS, UDP или TCP сервер; local допустим для прямых правил")
		}
		return map[string]any{"type": "local", "tag": tag}, nil
	}
	if net.ParseIP(value) != nil {
		value = "udp://" + net.JoinHostPort(value, "53")
	}
	u, err := url.Parse(value)
	if err != nil || u.User != nil || u.Hostname() == "" || u.RawQuery != "" || u.Fragment != "" {
		return nil, errors.New("Некорректный DNS-сервер")
	}
	// URL.Hostname can split an unbracketed IPv6 suffix into a port,
	// silently selecting a different resolver.
	if strings.Contains(u.Hostname(), ":") && !strings.HasPrefix(u.Host, "[") {
		return nil, errors.New("В URL DNS-сервера заключите IPv6-адрес в квадратные скобки")
	}
	ip := net.ParseIP(u.Hostname())
	if ip == nil {
		return nil, errors.New("Для bootstrap DNS задайте IP сервера, а имя TLS — настройкой сервера")
	}
	if ip.IsUnspecified() || ip.IsMulticast() {
		return nil, errors.New("Укажите конкретный IP-адрес DNS-сервера без групповой рассылки")
	}
	if u.Scheme != "https" && u.Scheme != "tls" && u.Scheme != "udp" && u.Scheme != "tcp" {
		return nil, errors.New("DNS: доступны HTTPS, TLS, UDP и TCP")
	}
	result := map[string]any{"type": u.Scheme, "tag": tag, "server": u.Hostname()}
	// Typed DNS servers in sing-box 1.12 already dial directly by default.
	// An explicit detour to an empty direct outbound fails at startup.
	if detour != "direct" {
		result["detour"] = detour
	}
	if u.Port() != "" {
		port, err := strconv.Atoi(u.Port())
		if err != nil || port < 1 || port > 65535 {
			return nil, errors.New("Некорректный порт DNS")
		}
		result["server_port"] = port
	}
	if u.Scheme == "https" && u.Path != "" {
		result["path"] = u.Path
	} else if u.Path != "" && u.Path != "/" {
		return nil, errors.New("Путь допустим только для DoH")
	}
	return result, nil
}
func BuildConfig(raw string, tun bool, interfaceName string, s ConnectionSettings) (map[string]any, error) {
	out, err := Outbound(raw)
	if err != nil {
		return nil, err
	}
	if err = ResolveEndpoint(out); err != nil {
		return nil, err
	}
	return BuildConfigWithOutbound(out, tun, interfaceName, s)
}

func BuildConfigWithOutbound(out map[string]any, tun bool, interfaceName string, s ConnectionSettings) (map[string]any, error) {
	return BuildConfigForOS(out, tun, interfaceName, s, runtime.GOOS)
}

const windowsTUNName = "Velum"

// A Linux socket lookup can return just a UID. Both process_name and
// process_path then miss. Keep sniff and DNS first (PreMatch stops at sniff)
// and only reject unknown TUN owners where the normal match could leak.
// ApplyExclusions calls this again for just the newly appended rules.
func protectProcessRoutes(rules []any, start int, windows bool) []any {
	knownPath := ".+"
	if windows {
		// sing-box 1.12.12 uses :System Idle Process and :System for
		// PID 0 and 4. Neither is an executable returned by Windows.
		knownPath = "^[^:]"
	}
	rejectUnknown := func(selector map[string]any) map[string]any {
		conditions := []any{
			map[string]any{"inbound": "tun"},
			map[string]any{"process_path_regex": []string{knownPath}, "invert": true},
		}
		if selector != nil {
			match := maps.Clone(selector)
			delete(match, "action")
			delete(match, "outbound")
			conditions = append(conditions, match)
		}
		return map[string]any{"type": "logical", "mode": "and", "rules": conditions, "action": "reject"}
	}

	guarded := make([]any, 0, len(rules))
	proxySeen := false
	for i, raw := range rules {
		r := raw.(map[string]any)
		if r["process_name"] != nil || r["process_path"] != nil {
			guarded = append(guarded, r)
			if r["action"] == "reject" {
				// Even final=proxy would bypass a process block. After this
				// guard every remaining TUN flow has a known executable.
				if i >= start {
					guarded = append(guarded, rejectUnknown(nil))
				}
				return append(guarded, rules[i+1:]...)
			}
			proxySeen = proxySeen || r["outbound"] == "proxy"
			continue
		}
		if i >= start && proxySeen && r["outbound"] == "direct" {
			// Preserve intervening decisions and unrelated destinations.
			// Keep the direct rule intact for the Linux return-route planner.
			guarded = append(guarded, rejectUnknown(r))
		}
		guarded = append(guarded, r)
	}
	return guarded
}

func BuildConfigForOS(out map[string]any, tun bool, interfaceName string, s ConnectionSettings, goos string) (map[string]any, error) {
	if s.MTU == 0 {
		s.MTU = 1400
	}
	if s.ProxyPort == 0 {
		s.ProxyPort = 2080
	}
	if s.Interface != "" {
		interfaceName = s.Interface
	}
	if s.Fragment {
		tls, ok := out["tls"].(map[string]any)
		if !ok {
			return nil, errors.New("Фрагментация доступна только для TLS-соединений")
		}
		tls["fragment"] = true
	}
	inbound := map[string]any{"type": "mixed", "tag": "local", "listen": "127.0.0.1", "listen_port": s.ProxyPort}
	inbounds := []any{inbound}
	var tunInbound map[string]any
	if tun {
		addresses := []string{"172.28.0.1/30"}
		if s.IPv6 == nil || *s.IPv6 {
			addresses = append(addresses, "fdfe:7665:6c75::1/126")
		}
		tunName := "velum0"
		strictRoute := true
		mtu := s.MTU
		if goos == "windows" {
			tunName = windowsTUNName
			// Windows supports strict_route: it marks unsupported networks
			// unreachable and prevents multi-homed DNS leaks. Keep it enabled;
			// auto_route plus route.auto_detect_interface prevents loops.
			strictRoute = true
			if s.MTU == 0 || s.MTU == 1400 {
				mtu = 1500
			}
		}
		tunInbound = map[string]any{
			"type":           "tun",
			"tag":            "tun",
			"interface_name": tunName,
			"address":        addresses,
			"mtu":            mtu,
			"auto_route":     true,
			"strict_route":   strictRoute,
		}
		if goos == "linux" {
			// Keep TCP inside the userspace stack. The system and mixed stacks
			// reinject synthetic TCP into the host INPUT chain.
			tunInbound["stack"] = "gvisor"
			tunInbound["file_descriptor"] = 3
			tunInbound["iproute2_table_index"] = LinuxTUNTable
			tunInbound["iproute2_rule_index"] = LinuxTUNRuleStart
		}
		if goos == "android" {
			// VpnService supplies the descriptor and owns all OS routes.
			// Do not expose the desktop mixed proxy or request a named TUN.
			inbounds = nil
			tunInbound["stack"] = "gvisor"
			tunInbound["auto_route"] = false
			delete(tunInbound, "strict_route")
			delete(tunInbound, "interface_name")
		}
		inbounds = append(inbounds, tunInbound)
	}
	rules := []any{map[string]any{"action": "sniff"}, map[string]any{"protocol": "dns", "action": "hijack-dns"}}
	dnsRules := []any{}
	var sets []any
	used := map[string]bool{}
	if s.RouteMode == "rules" {
		for _, rule := range s.Rules {
			r, e := compileRule(rule, true)
			if e != nil {
				return nil, e
			}
			if tun && rule.Type == "process" {
				// A path sent as process_name can never match filepath.Base.
				// Do not silently let an invalid proxy/block rule fall through.
				value := strings.TrimSpace(rule.Value)
				if goos == "windows" {
					// The daemon admits process rules only for owner v2.
					// Avoid mixed/system TCP and its Windows firewall exception.
					tunInbound["stack"] = "gvisor"
					if strings.ContainsAny(value, `/\:*?"<>|`) || strings.HasSuffix(value, ".") {
						return nil, errors.New("В Windows укажите имя процесса без пути, например Game.exe")
					}
					for _, c := range rule.Value {
						if c < ' ' || c == 0x7f {
							return nil, errors.New("Некорректное имя процесса Windows")
						}
					}
				}
				if goos == "linux" && (strings.Contains(value, `\`) || value == "/" || value == "." || value == ".." ||
					path.Clean(value) != value || !path.IsAbs(value) && strings.Contains(value, "/")) {
					return nil, errors.New("Укажите имя процесса или абсолютный путь Linux")
				}
			}
			if ids, ok := r["rule_set"].([]string); ok && !used[ids[0]] {
				id := ids[0]
				set, ok := s.sets[id]
				if !ok {
					return nil, errors.New("База маршрутизации не загружена")
				}
				sets = append(sets, map[string]any{"type": "inline", "tag": id, "rules": []geodata.Set{set}})
				used[id] = true
			}
			rules = append(rules, r)
			// DNS and traffic use the same normalized domains and first match.
			// A later direct suffix must not expose a proxied or blocked name.
			// Reuse the compiled selector, including exact vs suffix semantics.
			// An IP-only rule set must never select a DNS server.
			field := ""
			switch {
			case r["domain"] != nil:
				field = "domain"
			case r["domain_suffix"] != nil:
				field = "domain_suffix"
			case rule.Type == "geosite":
				field = "rule_set"
			}
			if field != "" {
				dnsRule := map[string]any{field: r[field], "action": r["action"]}
				switch rule.Action {
				case "direct":
					dnsRule["server"] = "direct-dns"
				case "proxy":
					dnsRule["server"] = "remote"
				}
				dnsRules = append(dnsRules, dnsRule)
			}
		}
	}
	if tun && (goos == "linux" || goos == "windows") && s.RouteMode == "rules" {
		rules = protectProcessRoutes(rules, 0, goos == "windows")
	}
	route := map[string]any{"auto_detect_interface": true, "final": "proxy", "rules": rules}
	if len(sets) > 0 {
		route["rule_set"] = sets
	}
	if interfaceName != "" {
		route["auto_detect_interface"] = false
		route["default_interface"] = interfaceName
	}
	remote, err := DNSServer(s.DNS, "remote", "proxy")
	if err != nil {
		return nil, err
	}
	directDNS := s.DirectDNS
	if directDNS == "" {
		directDNS = "local"
	}
	direct, err := DNSServer(directDNS, "direct-dns", "direct")
	if err != nil {
		return nil, err
	}
	return map[string]any{"log": map[string]any{"level": "info", "timestamp": true}, "inbounds": inbounds, "outbounds": []any{out, map[string]any{"type": "direct", "tag": "direct"}}, "dns": map[string]any{"servers": []any{remote, direct}, "final": "remote", "rules": dnsRules}, "route": route}, nil
}
