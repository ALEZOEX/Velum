package main

import (
	"errors"
	"regexp"
	"strings"
)

// Distinct action so an older daemon also rejects this GUI request. The
// caller's claimed SID is a veto only. It never becomes an ACL principal.
const guiInstallPrefix = "gui-install:"

// Bit 29 marks application-defined Windows errors. Keep this in sync with
// windows_service_install.dart and the SCM package test.
const guiAccountMismatchExit = 0x20564C01

var (
	guiSIDPattern         = regexp.MustCompile(`^S-1-[0-9]+(-[0-9]+)+$`)
	errGUIAccountMismatch = errors.New("GUI service installation requires elevation of the same Windows account")
)

func installForGUI(action, account string, currentSID func() (string, error), install func() error) error {
	expected, ok := strings.CutPrefix(action, guiInstallPrefix)
	if !ok || len(expected) > 184 || account != "" || !guiSIDPattern.MatchString(expected) {
		return errors.New("invalid GUI service installation request")
	}
	actual, err := currentSID()
	if err != nil || actual == "" || actual == serviceSystemSID {
		return errors.New("cannot verify GUI service installation account")
	}
	if actual != expected {
		return errGUIAccountMismatch
	}
	return install()
}
