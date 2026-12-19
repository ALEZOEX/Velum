package main

import (
	"os"
	"path/filepath"
	"runtime"
	"testing"
)

func TestServiceRuntimeUsesOnlySCMPaths(t *testing.T) {
	root := t.TempDir()
	name := "xray"
	if runtime.GOOS == "windows" {
		name += ".exe"
	}
	companion := filepath.Join(root, name)
	if err := os.WriteFile(companion, []byte("fixture only"), 0600); err != nil {
		t.Fatal(err)
	}
	registered := daemonConfig{
		core:      filepath.Join(root, "sing-box.exe"),
		tokenFile: filepath.Join(root, "token"),
		managedBy: "windows-service",
	}
	t.Setenv("VELUM_TOKEN_FILE", filepath.Join(root, "other"))
	for _, xray := range []string{"", companion} {
		cfg := registered
		cfg.xray = xray
		expected := cfg
		if err := resolvePaths(&cfg); err != nil || cfg != expected {
			t.Errorf("SCM paths changed on startup: %v, Xray=%q", err, cfg.xray)
		}
	}
	for _, tc := range []func(*daemonConfig){
		func(c *daemonConfig) { c.core = "" },
		func(c *daemonConfig) { c.tokenFile = "" },
		func(c *daemonConfig) { c.xray = "xray.exe" },
	} {
		cfg := registered
		tc(&cfg)
		if err := resolvePaths(&cfg); err == nil {
			t.Error("Missing or relative SCM path accepted")
		}
	}
	// A user-launched daemon still discovers the regular sibling.
	local := registered
	local.managedBy = ""
	if err := resolvePaths(&local); err != nil || local.xray != companion {
		t.Error("standalone daemon no longer discovers its companion")
	}
}

func TestServiceInstallUsesOnlyBundleSources(t *testing.T) {
	root, other := t.TempDir(), t.TempDir()
	paths := []string{"xray.exe", "sing-box.exe"}
	for _, name := range paths {
		if err := os.WriteFile(filepath.Join(other, name), []byte("fixture"), 0700); err != nil {
			t.Fatal(err)
		}
	}
	t.Setenv("PATH", other)
	exe := filepath.Join(root, "velumd.exe")
	cfg := daemonConfig{}
	if err := resolveInstallSources(&cfg, exe); err != nil || cfg.core != filepath.Join(root, "sing-box.exe") || cfg.xray != "" {
		t.Fatal("an incomplete bundle must not search PATH", err)
	}
	cfg = daemonConfig{core: filepath.Join(other, "sing-box.exe")}
	if err := resolveInstallSources(&cfg, exe); err != nil || cfg.xray != filepath.Join(other, "xray.exe") {
		t.Fatal("an explicit absolute core should select its own sibling", err)
	}
	if err := os.Mkdir(filepath.Join(root, "xray.exe"), 0700); err != nil {
		t.Fatal(err)
	}
	for _, cfg := range []daemonConfig{{}, {core: "sing-box.exe"}, {xray: "xray.exe"}} {
		if err := resolveInstallSources(&cfg, exe); err == nil {
			t.Fatal("accepted a non-regular sibling or relative source")
		}
	}
}
