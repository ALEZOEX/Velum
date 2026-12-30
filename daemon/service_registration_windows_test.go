//go:build windows

package main

import (
	"errors"
	"strings"
	"testing"
	"time"

	"golang.org/x/sys/windows"
	"golang.org/x/sys/windows/svc/mgr"
)

// Fixed examples of the command emitted by previous installers. The handles
// are placeholders for names already checked by the filesystem layer.
const legacyServiceLine = `"D:\Service Data\Velum\bin\velumd.exe" --service run --core "D:\Service Data\Velum\bin\sing-box.exe" --token-file "D:\Service Data\Velum\token"`
const legacyServiceXray = ` --xray "D:\Service Data\Velum\bin\xray.exe"`

func removalFixture() (*serviceTree, mgr.Config) {
	tree := &serviceTree{dir: `D:\Service Data\Velum`, files: map[string]windows.Handle{
		"velumd.exe": 1, "sing-box.exe": 2, "token": 3,
	}}
	return tree, mgr.Config{
		ServiceType: windows.SERVICE_WIN32_OWN_PROCESS, StartType: mgr.StartAutomatic,
		DisplayName: serviceDisplayName, Description: serviceDescription,
		ServiceStartName: "LocalSystem", BinaryPathName: legacyServiceLine,
	}
}

func TestServiceRegistrationCommands(t *testing.T) {
	for _, suffix := range []string{
		"", " --tun", ` --interface "Сеть 2"`, legacyServiceXray,
		" --tun" + legacyServiceXray + ` --interface "Former adapter"`,
	} {
		tree, cfg := removalFixture()
		cfg.BinaryPathName = legacyServiceLine + suffix
		if strings.Contains(suffix, "--xray") {
			tree.files["xray.exe"] = 4
		}
		if !tree.matchesRegistration(cfg) {
			t.Fatalf("rejected supported command %q", suffix)
		}
	}
	tree, cfg := removalFixture()
	tree.files["xray.exe"] = 4
	cfg.ServiceStartName, cfg.StartType = `NT AUTHORITY\LocalService`, mgr.StartDisabled
	cfg.BinaryPathName = legacyServiceLine + legacyServiceXray
	if !tree.matchesRegistration(cfg) {
		t.Fatal("disabled service or explicit account prevented removal")
	}
	cfg.BinaryPathName = strings.Replace(cfg.BinaryPathName, "xray.exe", "other.exe", 1)
	if tree.matchesRegistration(cfg) {
		t.Fatal("accepted foreign Xray path")
	}
	cfg.BinaryPathName = legacyServiceLine
	if tree.matchesRegistration(cfg) {
		t.Fatal("unreferenced Xray would be removed")
	}
}

func TestServiceRegistrationMismatch(t *testing.T) {
	tree, cfg := removalFixture()
	for _, cmd := range []string{
		"", strings.Replace(legacyServiceLine, "velumd.exe", "other.exe", 1),
		strings.Replace(legacyServiceLine, "sing-box.exe", `..\sing-box.exe`, 1),
		strings.Replace(legacyServiceLine, `\token`, `\token.old`, 1),
		strings.Replace(legacyServiceLine, "--service run", "--service install", 1),
		strings.ReplaceAll(legacyServiceLine, `"`, ""),
		legacyServiceLine + " --tun --tun", legacyServiceLine + " --interface Ethernet --tun",
		legacyServiceLine + legacyServiceXray, legacyServiceLine + " --core other.exe",
		legacyServiceLine + " --interface", legacyServiceLine + ` --interface ""`,
		legacyServiceLine + " --interface --tun", legacyServiceLine + " --interface " + strings.Repeat("x", 65),
		legacyServiceLine + ` --interface "unterminated`, legacyServiceLine + "\x00",
	} {
		cfg.BinaryPathName = cmd
		if tree.matchesRegistration(cfg) {
			t.Fatalf("accepted command %q", cmd)
		}
	}
	for _, name := range []string{"velumd.exe", "sing-box.exe", "token"} {
		tree, cfg := removalFixture()
		delete(tree.files, name)
		if tree.matchesRegistration(cfg) {
			t.Fatalf("accepted missing %s", name)
		}
	}
	for _, edit := range []func(*mgr.Config){
		func(c *mgr.Config) { c.ServiceType = windows.SERVICE_WIN32_SHARE_PROCESS },
		func(c *mgr.Config) { c.DisplayName = "Other" },
		func(c *mgr.Config) { c.Description = "" },
		func(c *mgr.Config) { c.Dependencies = []string{"Other"} },
		func(c *mgr.Config) { c.ServiceStartName = "" },
	} {
		tree, cfg := removalFixture()
		edit(&cfg)
		if tree.matchesRegistration(cfg) {
			t.Fatal("accepted inconsistent service metadata")
		}
	}
}

type testRemovalService struct {
	cfg     mgr.Config
	err     error
	deleted bool
}

func (s *testRemovalService) Config() (mgr.Config, error) { return s.cfg, s.err }
func (s *testRemovalService) Delete() error {
	s.deleted = true
	return windows.ERROR_ACCESS_DENIED
}

func TestServiceRegistrationCheckedAgainBeforeDeletion(t *testing.T) {
	tree, cfg := removalFixture()
	for _, service := range []*testRemovalService{{cfg: cfg, err: windows.ERROR_ACCESS_DENIED}, {}} {
		if del, err := tree.checkedServiceDeletion(service); err == nil || del != nil || service.deleted {
			t.Fatal("unreadable or foreign registration authorized removal")
		}
	}
	for _, edit := range []func(*testRemovalService){
		func(s *testRemovalService) { s.err = windows.ERROR_ACCESS_DENIED },
		func(s *testRemovalService) { s.cfg.ServiceStartName = `NT AUTHORITY\LocalService` },
		func(s *testRemovalService) { s.cfg.BinaryPathName += " --tun" },
		nil,
	} {
		service := &testRemovalService{cfg: cfg}
		del, err := tree.checkedServiceDeletion(service)
		if err != nil {
			t.Fatal(err)
		}
		if edit != nil {
			edit(service)
			if del() == nil || service.deleted {
				t.Fatal("deleted after a change or failed recheck")
			}
		} else if !errors.Is(del(), windows.ERROR_ACCESS_DENIED) || !service.deleted {
			t.Fatal("unchanged registration did not reach Delete or lost its error")
		}
	}
}

type testRecoveryService struct {
	actions   []mgr.RecoveryAction
	reset     uint32
	onFailure bool
	readError error
	change    func(*testRecoveryService)
}

func (s *testRecoveryService) SetRecoveryActions(a []mgr.RecoveryAction, reset uint32) error {
	s.actions, s.reset = append([]mgr.RecoveryAction(nil), a...), reset
	return nil
}
func (s *testRecoveryService) SetRecoveryActionsOnNonCrashFailures(enabled bool) error {
	s.onFailure = enabled
	if s.change != nil {
		s.change(s)
	}
	return nil
}
func (s *testRecoveryService) RecoveryActions() ([]mgr.RecoveryAction, error) {
	return s.actions, s.readError
}
func (s *testRecoveryService) ResetPeriod() (uint32, error) { return s.reset, nil }
func (s *testRecoveryService) RecoveryActionsOnNonCrashFailures() (bool, error) {
	return s.onFailure, nil
}

func TestServiceRecoveryReadback(t *testing.T) {
	s := new(testRecoveryService)
	if err := configureServiceRecovery(s); err != nil {
		t.Fatal(err)
	}
	if len(s.actions) != 3 || s.reset != 3600 || !s.onFailure {
		t.Fatalf("unexpected recovery settings: %+v", s)
	}
	for i, delay := range []time.Duration{5 * time.Second, 15 * time.Second, time.Minute} {
		if s.actions[i].Type != mgr.ServiceRestart || s.actions[i].Delay != delay {
			t.Fatalf("restart %d: %+v", i, s.actions[i])
		}
	}
	for name, change := range map[string]func(*testRecoveryService){
		"missing restart":    func(s *testRecoveryService) { s.actions = s.actions[:2] },
		"wrong action":       func(s *testRecoveryService) { s.actions[1].Type = mgr.NoAction },
		"wrong delay":        func(s *testRecoveryService) { s.actions[2].Delay++ },
		"wrong reset period": func(s *testRecoveryService) { s.reset = 0 },
		"crash only":         func(s *testRecoveryService) { s.onFailure = false },
		"read denied":        func(s *testRecoveryService) { s.readError = windows.ERROR_ACCESS_DENIED },
	} {
		t.Run(name, func(t *testing.T) {
			if configureServiceRecovery(&testRecoveryService{change: change}) == nil {
				t.Fatal("accepted inconsistent or unverifiable SCM recovery")
			}
		})
	}
}
