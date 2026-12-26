package main

import (
	"bytes"
	"encoding/base64"
	"encoding/hex"
	"strings"
	"testing"
)

func TestLogDiagnosticCredentials(t *testing.T) {
	for _, tc := range []struct {
		name string
		text string
	}{
		{"subscription", "HTTPS://provider.test/sub/private-part?key=more#name"},
		{"subscription request", "GET /sub/private-part?format=base64&ToKeN=private-tail"},
		{"subscription path", "HEAD /sub/private-part"},
		{"subscription parameter", "access_token=private-part"},
		{"subscription query", "?format=base64&KeY=private-part&token=private-tail"},
		{"xhttp link", "VlEsS://private-part@[2001:db8::1]:443?type=xhttp&path=%2Fprivate-tail"},
		{"hy2 link", "Hy2://private-part@[2001:db8::2]:443?obfs-password=private-tail"},
		{"wireguard link", "WiReGuArD://private-part"},
		{"proxy", "http://alice:private-part@proxy.test:8080"},
		{"header", "Authorization: BeArEr\tprivate-part.token+/=="},
		{"wireguard", "preshared_key=private-part"},
		{"xray", `{"pass":"private-part with \"quotes\" private-tail"}`},
	} {
		t.Run(tc.name, func(t *testing.T) {
			// A diagnostic can arrive before the session's secrets are known.
			var logs logBuffer
			line := "ERROR " + tc.text + " timeout"
			logs.add("error", line)
			for _, b := range []byte(line + "\n") {
				_, _ = logs.Write([]byte{b})
			}
			got := logs.entries()
			if len(got) != 2 {
				t.Fatalf("got %d entries, want 2", len(got))
			}
			for _, entry := range got {
				if entry.Level != "error" || !strings.HasPrefix(entry.Message, "ERROR ") ||
					!strings.HasSuffix(entry.Message, " timeout") || strings.Contains(entry.Message, "private-") {
					t.Fatal("credential exposed or diagnostic lost")
				}
			}
		})
	}
}

func TestLogXHTTPPath(t *testing.T) {
	var logs logBuffer
	cfg := map[string]any{"xhttpSettings": map[string]any{"path": "/private-path?mode=1"}}
	logs.setSecrets(collectSecrets(cfg, "", ""))
	logs.add("error", "XHTTP [2001:db8::1]:443 POST /private-path timeout opening /run/config.json")
	if got := logs.entries(); len(got) != 1 || got[0].Message != "XHTTP [2001:db8::1]:443 POST [скрыто] timeout opening /run/config.json" {
		t.Fatal("XHTTP path exposed or unrelated diagnostic lost")
	}
}

func TestLogOverlappingCredentials(t *testing.T) {
	var logs logBuffer
	logs.setSecrets([]string{"alice", "alice-private-part", "alice-private-part more"})
	logs.add("info", "account alice alice-private-part password=alice-private-part more")
	if got := logs.entries(); len(got) != 1 || got[0].Message != "account [скрыто] [скрыто] password=[скрыто]" {
		t.Fatal("replacing part of a password left its suffix visible")
	}
}

func TestLogCoreCredentialForms(t *testing.T) {
	raw := bytes.Repeat([]byte{0xab}, 32)
	cfg := map[string]any{
		"accounts": []any{map[string]any{"user": "bridge-user", "pass": "bridge-password"}},
		"users":    []any{map[string]any{"id": "0123456789ABCDEF0123456789ABCDEF"}},
		"reality":  map[string]any{"short_id": "bcdef012"},
		"peers":    []any{map[string]any{"pre_shared_key": base64.StdEncoding.EncodeToString(raw)}},
	}
	var logs logBuffer
	logs.setSecrets(collectSecrets(cfg, "", ""))
	logs.add("error", "rejected bridge-user bridge-password 01234567-89ab-cdef-0123-456789abcdef bcdef012 "+strings.ToUpper(hex.EncodeToString(raw)))
	if got := logs.entries(); len(got) != 1 || got[0].Message != "rejected"+strings.Repeat(" [скрыто]", 5) {
		t.Fatal("core credential exposed in diagnostic")
	}
}

func TestLogLongSubscriptionAcrossWrites(t *testing.T) {
	var logs logBuffer
	prefix := "ERROR https://provider.test/sub/"
	_, _ = logs.Write([]byte(prefix + strings.Repeat("a", 2048)))
	_, _ = logs.Write([]byte("private-tail\n" + prefix + strings.Repeat("b", maxLogLineBytes)))
	_, _ = logs.Write([]byte("private-tail\nnext\n"))
	got := logs.entries()
	if len(got) != 2 || got[0].Message != "ERROR [скрытая ссылка]" || got[1].Message != "next" {
		t.Fatal("long subscription leaked or following diagnostic lost")
	}
}

func TestLogOverflowSkipsWholeLine(t *testing.T) {
	raw := bytes.Repeat([]byte{0x42}, 32)
	key := base64.StdEncoding.EncodeToString(raw)
	ipc := hex.EncodeToString(raw)
	for _, split := range []bool{false, true} {
		var logs logBuffer
		logs.setSecrets(collectSecrets(map[string]any{"private_key": key}, "", ""))
		// Keeping the last 16 KiB would expose a suffix of the IPC key.
		oversized := ipc + strings.Repeat("x", maxLogLineBytes-len(ipc)/2)
		chunks := []string{"before\n" + oversized + "\nafter\n"}
		if split {
			chunks = []string{"before\n" + oversized[:maxLogLineBytes], oversized[maxLogLineBytes:], "\nafter\n"}
		}
		chunks = append(chunks, "ERROR "+key[:8], key[8:]+"\n")
		for _, chunk := range chunks {
			if n, err := logs.Write([]byte(chunk)); err != nil || n != len(chunk) {
				t.Fatalf("short write: %d of %d, %v", n, len(chunk), err)
			}
		}
		got := logs.entries()
		if len(got) != 3 || got[0].Message != "before" || got[1].Message != "after" ||
			got[2].Level != "error" || got[2].Message != "ERROR [скрыто]" {
			t.Fatalf("unexpected entries around oversized line (split=%t)", split)
		}
	}
}

func TestLogLimitAppliesPerLine(t *testing.T) {
	var logs logBuffer
	line := strings.Repeat("a", maxLogLineBytes)
	_, _ = logs.Write([]byte(line + "\n" + line))
	_, _ = logs.Write([]byte("\n"))
	if got := logs.entries(); len(got) != 2 {
		t.Fatalf("got %d entries for two lines at the limit", len(got))
	}
}

func TestLogClearSkipsRemainderOfSecret(t *testing.T) {
	for _, prefix := range []string{"", strings.Repeat("x", maxLogLineBytes)} {
		var logs logBuffer
		logs.setSecrets([]string{"secret-key"})
		_, _ = logs.Write([]byte("previous\n" + prefix + "secret-"))
		logs.clear()
		_, _ = logs.Write([]byte("key\nnew secret-key\n"))
		if got := logs.entries(); len(got) != 1 || got[0].Message != "new [скрыто]" {
			t.Fatal("clearing logs broke redaction across writes")
		}
	}
}

func TestDisconnectReleasesLogSecrets(t *testing.T) {
	var s service
	s.logs.setSecrets([]string{"secret-key"})
	_, _ = s.logs.Write([]byte("old secret-key\nsecret-"))
	if err := s.stop(); err != nil {
		t.Fatal(err)
	}
	if s.logs.secrets != nil || s.logs.pending != "" || s.logs.discard {
		t.Fatal("disconnected log buffer retained session data")
	}
	if got := s.logs.entries(); len(got) < 1 || got[0].Message != "old [скрыто]" {
		t.Fatal("disconnect lost redacted history")
	}
}
