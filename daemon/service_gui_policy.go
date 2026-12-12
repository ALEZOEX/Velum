package main

import (
	"errors"
	"strings"
)

// Distinct action so an older daemon also rejects this GUI request. The
// caller's claimed SID is a veto only. It never becomes an ACL principal.
const guiInstallPrefix = "gui-install:"

func installForGUI(action, account string, currentSID func() (string, error), install func() error) error {
	expected, ok := strings.CutPrefix(action, guiInstallPrefix)
	if !ok || !strings.HasPrefix(expected, "S-1-") || len(expected) > 184 || account != "" {
		return errors.New("invalid GUI service installation request")
	}
	actual, err := currentSID()
	if err != nil || actual != expected || actual == serviceSystemSID {
		return errors.New("GUI service installation requires elevation of the same Windows account")
	}
	return install()
}
