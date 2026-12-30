package main

import (
	"errors"
	"reflect"
	"testing"
)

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

// A refused identity must not enter the update plan. Once the service is
// registered, a failed rollback must remain distinguishable from a clean one.
func TestServiceGUIUpdateRollbackErrors(t *testing.T) {
	const caller = "S-1-5-21-100-200-300-1001"
	const other = "S-1-5-21-100-200-300-500"
	startErr := errors.New("service failed to start")
	rollbackErr := errors.New("service deletion failed")
	for _, tc := range []struct {
		name, actual          string
		lookupErr, cleanupErr error
	}{
		{"alternate administrator", other, nil, nil},
		{"failed identity lookup", caller, errors.New("token lookup failed for " + caller), nil},
		{"successful rollback", caller, nil, nil},
		{"failed rollback", caller, nil, rollbackErr},
	} {
		t.Run(tc.name, func(t *testing.T) {
			var calls []string
			step := func(name string, failure error) func() error {
				return func() error {
					calls = append(calls, name)
					return failure
				}
			}
			err := installForGUI(guiInstallPrefix+caller, "", func() (string, error) {
				return tc.actual, tc.lookupErr
			}, func() error {
				return runServiceInstall(serviceInstallPlan{
					elevate: step("elevate", nil), prepare: step("prepare", nil),
					files:  []func() error{step("token", nil), step("copy", nil)},
					verify: step("verify", nil), register: step("register", nil),
					start: step("start", startErr), rollback: step("rollback", tc.cleanupErr),
				})
			})
			if tc.actual != caller || tc.lookupErr != nil {
				want := "GUI service installation requires elevation of the same Windows account"
				if tc.lookupErr != nil {
					want = "cannot verify GUI service installation account"
				}
				if len(calls) != 0 || err == nil || err.Error() != want {
					t.Fatalf("expected identity refusal before installation, steps = %v", calls)
				}
				return
			}
			want := []string{"elevate", "prepare", "token", "copy", "verify", "register", "start", "rollback"}
			if !reflect.DeepEqual(calls, want) {
				t.Fatalf("unexpected update steps = %v", calls)
			}
			if !errors.Is(err, startErr) || errors.Is(err, rollbackErr) != (tc.cleanupErr != nil) {
				t.Fatalf("unexpected update error = %v", err)
			}
		})
	}
}
