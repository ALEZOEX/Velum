//go:build windows

package main

import (
	"errors"
	"strings"
	"testing"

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
