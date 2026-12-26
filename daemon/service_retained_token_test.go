package main

import (
	"strings"
	"testing"
)

func TestServiceGUIRetainedTokenContent(t *testing.T) {
	const caller = "S-1-5-21-100-200-300-1001"
	secret := strings.Repeat("a", 64)
	for _, tc := range []struct {
		name, data string
		allow      bool
	}{
		{"original", secret + "\r\n", true},
		{"legacy minimum", strings.Repeat("x", 32), true},
		{"two tokens", secret + "\r\n" + secret, false},
		{"embedded NUL", secret + "\x00x", false},
		{"invalid UTF-8", secret + "\xff", false},
		{"UTF-8 BOM", "\uFEFF" + secret, false},
		{"oversize", secret + strings.Repeat(" ", 193), false},
	} {
		t.Run(tc.name, func(t *testing.T) {
			err := installForGUI(guiInstallPrefix+caller, "", func() (string, error) {
				return caller, nil
			}, func() error {
				return validateRetainedServiceToken(strings.NewReader(tc.data))
			})
			if (err == nil) != tc.allow {
				t.Fatalf("unexpected installation result, allowed = %v", err == nil)
			}
			if err != nil && strings.Contains(err.Error(), secret) {
				t.Fatal("retained token leaked in error")
			}
		})
	}
}
