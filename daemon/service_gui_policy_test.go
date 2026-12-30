package main

import (
	"errors"
	"strings"
	"testing"
)

func TestServiceGUIAccountGate(t *testing.T) {
	const caller = "S-1-5-21-100-200-300-1001"
	for _, tc := range []struct {
		name, action, account, actual string
		queryErr                      error
		allow, mismatch               bool
	}{
		{name: "same user", action: guiInstallPrefix + caller, actual: caller, allow: true},
		{name: "alternate admin", action: guiInstallPrefix + caller, actual: "S-1-5-21-100-200-300-500", mismatch: true},
		{name: "missing", action: guiInstallPrefix, actual: caller},
		{name: "legacy action", action: "install", actual: caller},
		{name: "custom account", action: guiInstallPrefix + caller, actual: caller, account: "Other"},
		{name: "query denied", action: guiInstallPrefix + caller, actual: "S-1-0-0", queryErr: errors.New("fail")},
		{name: "unknown identity", action: guiInstallPrefix + caller},
		{name: "SYSTEM", action: guiInstallPrefix + serviceSystemSID, actual: serviceSystemSID},
		{name: "appended flags", action: guiInstallPrefix + caller + " --tun", actual: caller},
	} {
		t.Run(tc.name, func(t *testing.T) {
			calls := 0
			err := installForGUI(tc.action, tc.account, func() (string, error) { return tc.actual, tc.queryErr }, func() error { calls++; return nil })
			if (err == nil) != tc.allow || (calls == 1) != tc.allow || calls > 1 {
				t.Fatalf("install calls=%d, error=%v", calls, err)
			}
			if errors.Is(err, errGUIAccountMismatch) != tc.mismatch {
				t.Fatal("only a different account should report a UAC mismatch")
			}
			if err != nil && strings.Contains(err.Error(), "S-1-") {
				t.Fatal("SID leaked in error")
			}
		})
	}
}
