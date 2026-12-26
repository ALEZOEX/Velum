package main

import "testing"

func TestServiceGUIRetainedTokenReader(t *testing.T) {
	const original = "S-1-5-21-100-200-300-1001"
	const other = "S-1-5-21-100-200-300-1002"

	// Model the protected token left after removal, independently of
	// serviceExpectedACEs. Only the original reader has FILE_GENERIC_READ.
	token := serviceObjectSecurity{
		owner: serviceAdminsSID, daclPresent: true, protected: true, links: 1,
		aces: []serviceACE{
			{sid: serviceSystemSID, mask: serviceFullAccess},
			{sid: serviceAdminsSID, mask: serviceFullAccess},
			{sid: original, mask: 0x120089},
		},
	}
	for _, tc := range []struct {
		name, caller, elevated string
		checkACL, allow        bool
	}{
		{"original installer", original, original, true, true},
		{"alternate UAC credentials", other, original, false, false},
		{"different installer with own consent", other, other, true, false},
	} {
		t.Run(tc.name, func(t *testing.T) {
			checked := false
			err := installForGUI(guiInstallPrefix+tc.caller, "", func() (string, error) {
				return tc.elevated, nil
			}, func() error {
				checked = true
				return validateServiceObject(token, false, tc.elevated, true)
			})
			if checked != tc.checkACL || (err == nil) != tc.allow {
				t.Fatalf("checked ACL = %v, error = %v", checked, err)
			}
		})
	}
}
