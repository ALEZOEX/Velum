package main

import (
	"bytes"
	"encoding/base64"
	"encoding/hex"
	"regexp"
	"slices"
	"strings"
	"sync"
	"time"
)

const maxLogLineBytes = 16 << 10

type LogEntry struct {
	Time    string `json:"time"`
	Level   string `json:"level"`
	Message string `json:"message"`
}
type logBuffer struct {
	mu      sync.Mutex
	lines   []LogEntry
	pending string
	discard bool
	secrets []string
}

var ansi = regexp.MustCompile(`\x1b\[[0-9;]*m`)
var linkSecret = regexp.MustCompile(`(?i)(https?|wireguard|vless|vmess|ss|trojan|hysteria2|hy2|socks5?)://[^\s"]+`)

// HTTP diagnostics can print the request target without a scheme or host.
// Both the path and the query can carry subscription credentials.
var requestSecret = regexp.MustCompile(`(?i)\b(GET|HEAD)[ \t]+/(?:sub/|[^\s"?]*\?)[^\s"]+`)
var queryKeySecret = regexp.MustCompile(`(?i)([?&]key=)[^&\s"]+`)
var authSecret = regexp.MustCompile(`(?i)\b(Bearer|Basic)[ \t]+[^\s"]+`)

// Cover WireGuard IPC assignments and quoted Xray JSON even when the
// corresponding credentials are absent from the active profile.
var fieldSecret = regexp.MustCompile(`(?i)(\b(?:private_?key|pre_?shared_?key|public_?key|short_?id|` +
	`(?:(?:access|api|subscription)[_-]?)?token|api[_-]?key|pass(?:word)?|user(?:name)?|uuid)["']?[ \t]*[:=][ \t]*)` +
	`(?:"(?:\\.|[^"\\])*"?|'(?:\\.|[^'\\])*'?|\S+)`)

func (l *logBuffer) setSecrets(values []string) {
	l.mu.Lock()
	defer l.mu.Unlock()
	// Replacing a username first can expose the rest of a longer password.
	l.secrets = slices.Clone(values)
	slices.SortFunc(l.secrets, func(a, b string) int { return len(b) - len(a) })
	l.pending = ""
	l.discard = false
}
func collectSecrets(cfg map[string]any, uri, apiSecret string) []string {
	result := []string{uri, apiSecret}
	var visit func(any)
	visit = func(v any) {
		switch value := v.(type) {
		case map[string]any:
			for k, v := range value {
				switch k {
				case "xhttpSettings":
					// Xray may log the configured path separately from its query.
					settings, _ := v.(map[string]any)
					path, _ := settings["path"].(string)
					base, _, _ := strings.Cut(path, "?")
					if len(path) >= 4 {
						result = append(result, path)
						if base != path && len(base) >= 4 {
							result = append(result, base)
						}
					}
				case "password", "uuid", "public_key", "private_key", "pre_shared_key", "username", "id", "user", "pass", "publicKey", "privateKey", "shortId", "short_id":
					if text, ok := v.(string); ok && len(text) >= 4 {
						result = append(result, text)
						// Cores can render compact or uppercase IDs as canonical UUIDs.
						if k == "id" || k == "uuid" {
							id := strings.ToLower(strings.ReplaceAll(text, "-", ""))
							if len(id) == 32 {
								result = append(result, id, id[:8]+"-"+id[8:12]+"-"+id[12:16]+"-"+id[16:20]+"-"+id[20:])
							}
						}
						// The WireGuard IPC setup diagnostic in sing-box 1.12
						// includes key bytes in hex rather than original Base64.
						if k == "private_key" || k == "pre_shared_key" || k == "public_key" {
							if data, err := base64.StdEncoding.DecodeString(text); err == nil && len(data) == 32 {
								ipc := hex.EncodeToString(data)
								result = append(result, ipc, strings.ToUpper(ipc))
								clear(data)
							}
						}
					}
				}
				visit(v)
			}
		case []any:
			for _, v := range value {
				visit(v)
			}
		}
	}
	visit(cfg)
	return result
}
func (l *logBuffer) clean(value string) string {
	value = ansi.ReplaceAllString(value, "")
	value = linkSecret.ReplaceAllString(value, "[скрытая ссылка]")
	value = requestSecret.ReplaceAllString(value, "${1} [скрытая ссылка]")
	value = authSecret.ReplaceAllString(value, "${1} [скрыто]")
	for _, secret := range l.secrets {
		if len(secret) >= 4 {
			value = strings.ReplaceAll(value, secret, "[скрыто]")
		}
	}
	// Match complete known passwords before parsing unquoted fields with spaces.
	value = queryKeySecret.ReplaceAllString(value, "${1}[скрыто]")
	value = fieldSecret.ReplaceAllString(value, "${1}[скрыто]")
	if len(value) > 2048 {
		value = value[:2048] + "…"
	}
	return strings.TrimSpace(value)
}
func (l *logBuffer) append(level, message string) {
	message = l.clean(message)
	if message == "" {
		return
	}
	l.lines = append(l.lines, LogEntry{Time: time.Now().UTC().Format(time.RFC3339), Level: level, Message: message})
	if len(l.lines) > 300 {
		l.lines = append([]LogEntry(nil), l.lines[len(l.lines)-300:]...)
	}
}
func (l *logBuffer) add(level, message string) {
	l.mu.Lock()
	defer l.mu.Unlock()
	l.append(level, message)
}
func (l *logBuffer) Write(p []byte) (int, error) {
	l.mu.Lock()
	defer l.mu.Unlock()
	n := len(p)
	for len(p) > 0 {
		part, rest, complete := bytes.Cut(p, []byte("\n"))
		p = rest
		// Truncating the beginning can leave a key suffix that clean cannot
		// recognize. Skip the entire oversized line, including later writes.
		if l.discard || len(part) > maxLogLineBytes-len(l.pending) {
			l.pending = ""
			l.discard = !complete
			continue
		}
		l.pending += string(part)
		if !complete {
			break
		}
		line := l.pending
		l.pending = ""
		level := "info"
		upper := strings.ToUpper(line)
		if strings.Contains(upper, "ERROR") || strings.Contains(upper, "FATAL") {
			level = "error"
		}
		l.append(level, line)
	}
	return n, nil
}
func (l *logBuffer) entries() []LogEntry {
	l.mu.Lock()
	defer l.mu.Unlock()
	result := make([]LogEntry, len(l.lines))
	copy(result, l.lines)
	return result
}
func (l *logBuffer) clear() {
	l.mu.Lock()
	defer l.mu.Unlock()
	l.lines = nil
	// The writer may still be in the middle of a secret.
	l.discard = l.discard || l.pending != ""
	l.pending = ""
}
