package main

import (
	"bytes"
	"encoding/base64"
	"encoding/hex"
	"strings"
	"testing"
)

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
