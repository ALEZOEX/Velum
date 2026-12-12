//go:build integration

package wireguardprofile

import (
	"bytes"
	"context"
	"encoding/json"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

// This test only invokes "version" and "check", never "run". The synthetic
// profile travels to the child via stdin, not a file or process arguments.
func TestPinnedSingBoxCheck(t *testing.T) {
	binary := os.Getenv("VELUM_WG_CORE")
	if !filepath.IsAbs(binary) {
		t.Fatal("set VELUM_WG_CORE to a trusted absolute sing-box path")
	}
	ctx, cancel := context.WithTimeout(t.Context(), 20*time.Second)
	defer cancel()
	version, err := exec.CommandContext(ctx, binary, "version", "--name").Output()
	if err != nil || strings.TrimSpace(string(version)) != "1.12.12" {
		t.Fatal("expected sing-box 1.12.12")
	}
	for name, address := range map[string]string{
		"IPv4":     "192.0.2.1:51820",
		"IPv6":     "[2001:db8::1]:51820",
		"hostname": "vpn.example:51820",
	} {
		t.Run(name, func(t *testing.T) {
			p, err := Parse([]byte(strings.Replace(config(), "192.0.2.1:51820", address, 1)))
			if err != nil {
				t.Fatal(err)
			}
			raw, err := p.EndpointJSON("wg-test")
			if err != nil {
				t.Fatal(err)
			}
			input, err := json.Marshal(map[string]any{
				"endpoints": []json.RawMessage{raw},
				"route":     map[string]string{"final": "wg-test"},
			})
			if err != nil {
				t.Fatal("encoding test configuration failed")
			}
			cmd := exec.CommandContext(ctx, binary, "check", "-c", "stdin")
			cmd.Dir = t.TempDir()
			cmd.Stdin = bytes.NewReader(input)
			output, err := cmd.CombinedOutput()
			if os.Getenv("VELUM_WG_EXPECT_MISSING") == "1" {
				if err == nil || !bytes.Contains(output, []byte("WireGuard is not included in this build")) {
					t.Fatal("expected the explicit missing-build-tag diagnostic")
				}
				return
			}
			if err != nil {
				t.Fatalf("sing-box check failed (%v), verify with_wireguard and with_gvisor", err)
			}
		})
	}
}
