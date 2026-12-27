package geodata

import (
	"bytes"
	"context"
	"encoding/base64"
	"errors"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func TestImportRequest(t *testing.T) {
	// Pin a synthetic source with two padding characters. Keep this test serial.
	raw := []byte(sample + strings.Repeat(" ", 3-(len(sample)+2)%3))
	target := fixture("geosite:test", raw, 1, "example.org")
	old := catalog[0]
	catalog[0] = target
	t.Cleanup(func() { catalog[0] = old })
	dir := filepath.Join(t.TempDir(), "cache")
	data := base64.StdEncoding.EncodeToString(raw)
	if !strings.HasSuffix(data, "IA==") {
		t.Fatal("fixture requires a final single space in its own base64 quantum")
	}
	request := func(value string) string {
		return `{"data":"` + value + `","id":"geosite:test"}`
	}
	valid := request(data)
	prefix := valid[:len(valid)-1]
	for _, tc := range []struct {
		name, body string
		want       error
	}{
		{"empty", "", ErrInvalid},
		{"truncated", prefix, ErrInvalid},
		{"extra object", valid + "{}", ErrInvalid},
		{"trailing fragment", valid + "{", ErrInvalid},
		{"duplicate id", prefix + `,"\u0069d":"geosite:test"}`, ErrInvalid},
		{"duplicate data", prefix + `,"data":"` + data + `"}`, ErrInvalid},
		{"null revision", prefix + `,"revision":null}`, ErrInvalid},
		{"duplicate revision", prefix + `,"revision":"","revision":""}`, ErrInvalid},
		{"unknown revision", prefix + `,"revision":"latest"}`, ErrUnknown},
		{"wrong catalog", prefix + `,"revision":"` + ReviewedVersion + `"}`, ErrUnknown},
		{"empty key", prefix + `,"":"secret"}`, ErrInvalid},
		{"path", prefix + `,"path":"/secret"}`, ErrInvalid},
		{"caller digest", prefix + `,"sha256":"` + target.SHA256 + `"}`, ErrInvalid},
		{"case", strings.Replace(valid, "id", "ID", 1), ErrInvalid},
		{"missing id", `{"data":"` + data + `"}`, ErrInvalid},
		{"missing data", `{"id":"geosite:test"}`, ErrInvalid},
		{"empty data", request(""), ErrInvalid},
		{"null", `{"id":"geosite:test","data":null}`, ErrInvalid},
		{"nested", `{"id":"geosite:test","data":["secret"]}`, ErrInvalid},
		{"unknown", strings.Replace(valid, target.ID, "/secret", 1), ErrUnknown},
		{"unpadded", request(strings.TrimSuffix(data, "==")), ErrInvalid},
		{"nonzero padding bits", request(strings.TrimSuffix(data, "A==") + "B=="), ErrInvalid},
		{"line breaks", request(data + `\r\n\r\n`), ErrInvalid},
		{"url alphabet", request("_" + data[1:]), ErrInvalid},
		{"wrong size", request(data[4:]), ErrIntegrity},
		{"same encoded length", request(strings.TrimSuffix(data, "==") + "AA"), ErrIntegrity},
		{"wrong digest", request("A" + data[1:]), ErrIntegrity},
	} {
		t.Run(tc.name, func(t *testing.T) {
			got, err := ImportRequest(t.Context(), dir, []byte(tc.body))
			if got != nil || err != tc.want {
				t.Fatalf("got %d response bytes and %v, want %v", len(got), err, tc.want)
			}
			if _, err := os.Lstat(dir); !errors.Is(err, os.ErrNotExist) {
				t.Fatal("rejected request touched the cache")
			}
		})
	}

	ctx, cancel := context.WithCancel(t.Context())
	cancel()
	if _, err := ImportRequest(ctx, dir, []byte(valid)); err != context.Canceled {
		t.Fatal("canceled request was not rejected")
	}
	body := []byte(valid + strings.Repeat(" ", MaxImportRequest-len(valid)))
	inventory, err := ImportRequest(t.Context(), dir, body)
	if err != nil || !bytes.Contains(inventory, []byte(target.SHA256)) || bytes.Contains(inventory, []byte(data)) {
		t.Fatalf("unexpected import response at limit: %v", err)
	}
	saved, err := os.ReadFile(filepath.Join(dir, target.SHA256+".json"))
	if err != nil || !bytes.Equal(saved, raw) {
		t.Fatalf("source bytes did not round-trip: %v", err)
	}
}

func TestImportRequestRejectsOversizeBeforeAllocation(t *testing.T) {
	body := bytes.Repeat([]byte(" "), MaxImportRequest+1)
	ctx := t.Context()
	if n := testing.AllocsPerRun(5, func() {
		if _, err := ImportRequest(ctx, "", body); err != ErrInvalid {
			t.Fatal("oversized request was not rejected")
		}
	}); n != 0 {
		t.Fatalf("oversized request allocated %v times", n)
	}
}
