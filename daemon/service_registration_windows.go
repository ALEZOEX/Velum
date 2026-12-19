//go:build windows

package main

import (
	"errors"
	"fmt"
	"path/filepath"
	"reflect"
	"strings"

	"golang.org/x/sys/windows"
	"golang.org/x/sys/windows/svc/mgr"
)

// Keep the command shared with the installer. Previous alpha installers used
// the same argument order, including for custom service accounts.
func serviceCommand(dir string, tun, xray bool, iface string) []string {
	bin := filepath.Join(dir, "bin")
	args := []string{filepath.Join(bin, "velumd.exe"), "--service", "run",
		"--core", filepath.Join(bin, "sing-box.exe"), "--token-file", filepath.Join(dir, "token")}
	if tun {
		args = append(args, "--tun")
	}
	if xray {
		args = append(args, "--xray", filepath.Join(bin, "xray.exe"))
	}
	if iface != "" {
		args = append(args, "--interface", iface)
	}
	return args
}

func (t *serviceTree) matchesRegistration(c mgr.Config) bool {
	if c.ServiceType != windows.SERVICE_WIN32_OWN_PROCESS || c.DisplayName != serviceDisplayName ||
		c.Description != serviceDescription || c.ServiceStartName == "" ||
		c.LoadOrderGroup != "" || len(c.Dependencies) != 0 {
		return false
	}
	for _, file := range []string{"velumd.exe", "sing-box.exe", "token"} {
		if _, ok := t.files[file]; !ok {
			return false
		}
	}
	argv, err := windows.DecomposeCommandLine(c.BinaryPathName)
	n := len(argv)
	if err != nil || n < 7 {
		return false
	}
	// Recover only the two operator choices. An old adapter may no longer
	// exist, so uninstall must not look it up.
	iface := ""
	if argv[n-2] == "--interface" {
		iface = argv[n-1]
		if strings.TrimSpace(iface) == "" || len(iface) > 64 || strings.HasPrefix(iface, "--") || strings.ContainsAny(iface, "\r\n\"") {
			return false
		}
	}
	_, xray := t.files["xray.exe"]
	want := serviceCommand(t.dir, n > 7 && argv[7] == "--tun", xray, iface)
	return c.BinaryPathName == windows.ComposeCommandLine(want)
}

type removalService interface {
	Config() (mgr.Config, error)
	Delete() error
}

// Read the registration before Stop. Keep the same SCM handle and recheck
// immediately before DeleteService, including any changes during shutdown.
func (t *serviceTree) checkedServiceDeletion(s removalService) (func() error, error) {
	initial, err := s.Config()
	if err != nil {
		return nil, fmt.Errorf("read service registration before uninstall: %w", err)
	}
	if !t.matchesRegistration(initial) {
		return nil, errors.New("service registration does not match the verified Velum installation")
	}
	return func() error {
		current, err := s.Config()
		if err != nil {
			return fmt.Errorf("recheck service registration before deletion: %w", err)
		}
		if !reflect.DeepEqual(current, initial) {
			return errors.New("service registration changed during uninstall")
		}
		return s.Delete()
	}, nil
}
