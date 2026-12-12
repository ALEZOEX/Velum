package main

import "testing"

func TestServiceGUIProcessIdentity(t *testing.T) {
	sid, err := currentUserSID()
	if err != nil {
		t.Fatal(err)
	}
	for _, tc := range []struct {
		name, expected string
		allow          bool
	}{
		{"own SID", sid, sid != serviceSystemSID},
		{"another SID", "S-1-0-0", false},
	} {
		t.Run(tc.name, func(t *testing.T) {
			called := false
			err := installForGUI(guiInstallPrefix+tc.expected, "", currentUserSID, func() error {
				called = true
				return nil
			})
			if called != tc.allow || (err == nil) != tc.allow {
				t.Fatalf("unexpected installer call=%t, error=%v", called, err)
			}
		})
	}
}
