//go:build geo_review

package geodata

import (
	"bytes"
	"cmp"
	"crypto/sha256"
	"encoding/json"
	"errors"
	"fmt"
	"math/big"
	"net/netip"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"
)

func TestGeoSnapshotDiff(t *testing.T) {
	dir := os.Getenv("VELUM_GEO_SNAPSHOTS")
	revision := os.Getenv("VELUM_GEO_CANDIDATE")
	if !filepath.IsAbs(dir) || !commitID.MatchString(revision) || revision == Version {
		t.Fatal("set absolute VELUM_GEO_SNAPSHOTS and a distinct full lowercase VELUM_GEO_CANDIDATE commit")
	}
	root, err := os.OpenRoot(dir)
	if err != nil {
		t.Fatal(err)
	}
	defer root.Close()
	t.Logf("base=%s candidate=%s files=%d", Version, revision, len(catalog))
	for _, pin := range catalog {
		report, err := compareSnapshot(root, pin, revision)
		if err != nil {
			t.Errorf("%s: %v", pin.ID, err)
			continue
		}
		t.Log(report)
	}
}

func compareSnapshot(root *os.Root, pin source, revision string) (string, error) {
	base, err := readSnapshot(root, pin)
	if err != nil {
		return "", fmt.Errorf("base: %w", err)
	}
	before, err := pin.parse(base)
	if err != nil {
		return "", fmt.Errorf("base: %w", err)
	}

	// Copy only the trusted constraints. Candidate metadata is local to this review.
	next := source{Entry: Entry{ID: pin.ID, Version: revision}, probe: pin.probe, regex: pin.regex}
	data, err := readSnapshot(root, next)
	if err != nil {
		return "", fmt.Errorf("candidate: %w", err)
	}
	report, err := candidateReport(pin, next, base, data, before)
	if !errors.Is(err, ErrInvalid) || len(pin.regex) < 2 {
		return report, err
	}

	// Diagnose a permutation only on the rejection path. Never compile an
	// unapproved expression or return a successful review from this branch.
	var file struct {
		Rules []struct {
			Regex []string `json:"domain_regex"`
		}
	}
	if json.Unmarshal(data, &file) != nil || len(file.Rules) != 1 || len(file.Rules[0].Regex) != len(pin.regex) {
		return "", err
	}
	order := make([]int, len(pin.regex))
	next.regex = make([]string, len(pin.regex))
	for i, expr := range file.Rules[0].Regex {
		index := slices.Index(pin.regex, expr)
		if index < 0 || slices.Contains(order[:i], index+1) {
			return "", err
		}
		order[i], next.regex[i] = index+1, pin.regex[index]
	}
	if slices.Equal(next.regex, pin.regex) {
		return "", err
	}
	// The loose header read cannot establish validity. Require the complete
	// strict schema, probe and all other checks before emitting any details.
	detail, retryErr := candidateReport(pin, next, base, data, before)
	if retryErr != nil {
		return "", err
	}
	return "", fmt.Errorf("%w: rejected domain_regex order %v (diagnostic only): %s", err, order, detail)
}

func candidateReport(pin, next source, base, data []byte, before Set) (string, error) {
	// Count with the same strict field handlers and normalization as Parse.
	// Then run the complete parser, including EOF, probe and regex checks.
	p := parser{dec: json.NewDecoder(bytes.NewReader(data)), id: next.ID, regex: next.regex}
	p.dec.UseNumber()
	if !p.object(p.field) {
		return "", fmt.Errorf("candidate: %w", ErrInvalid)
	}
	next.Count, next.Size, next.SHA256 = p.count, len(data), fmt.Sprintf("%x", sha256.Sum256(data))
	after, err := next.parse(data)
	if err != nil {
		return "", fmt.Errorf("candidate: %w", err)
	}
	// Both files are now strictly validated. Even a supported format change
	// requires independent review.
	var oldHeader, newHeader struct{ Version int }
	if json.Unmarshal(base, &oldHeader) != nil || json.Unmarshal(data, &newHeader) != nil || oldHeader != newHeader {
		return "", fmt.Errorf("format version changed: %w", ErrInvalid)
	}

	var out strings.Builder
	fmt.Fprintf(&out, "%s bytes=%d->%d count=%d->%d sha256=%s->%s", pin.ID, pin.Size, next.Size, pin.Count, next.Count, pin.SHA256, next.SHA256)
	if len(before.IPCIDR) > 0 {
		describeDelta(&out, "ip_cidr", before.IPCIDR, after.IPCIDR)
		v4, v6 := addressCounts(before.IPCIDR)
		w4, w6 := addressCounts(after.IPCIDR)
		fmt.Fprintf(&out, " IPv4=%s->%s IPv6=%s->%s", v4, w4, v6, w6)
	} else {
		describeDelta(&out, "domain", before.Domain, after.Domain)
		describeDelta(&out, "domain_suffix", before.DomainSuffix, after.DomainSuffix)
		describeDelta(&out, "domain_regex", before.DomainRegex, after.DomainRegex)
	}
	return out.String(), nil
}

func describeDelta(out *strings.Builder, kind string, before, after []string) {
	fmt.Fprintf(out, " %s=%d->%d", kind, len(before), len(after))
	diff := func(sign string, left, right []string) {
		seen := make(map[string]bool, len(right))
		for _, v := range right {
			seen[v] = true
		}
		var changed []string
		for _, v := range left {
			if !seen[v] {
				changed = append(changed, v)
			}
		}
		slices.Sort(changed)
		fmt.Fprintf(out, " %s%d", sign, len(changed))
		if len(changed) > 0 {
			fmt.Fprintf(out, "%q", changed[:min(3, len(changed))])
		}
	}
	diff("+", after, before)
	diff("-", before, after)
}

// Count the union of validated prefixes without enumerating addresses.
// Sorted by start then shortest mask, nested ranges follow their container.
func addressCounts(values []string) (*big.Int, *big.Int) {
	prefixes := make([]netip.Prefix, len(values))
	for i, value := range values {
		prefixes[i] = netip.MustParsePrefix(value)
	}
	slices.SortFunc(prefixes, func(a, b netip.Prefix) int {
		if c := a.Addr().Compare(b.Addr()); c != 0 {
			return c
		}
		return cmp.Compare(a.Bits(), b.Bits())
	})
	v4, v6 := new(big.Int), new(big.Int)
	var last netip.Prefix
	for _, p := range prefixes {
		if last.Contains(p.Addr()) {
			continue
		}
		last = p
		total := v6
		if p.Addr().Is4() {
			total = v4
		}
		total.Add(total, new(big.Int).Lsh(big.NewInt(1), uint(p.Addr().BitLen()-p.Bits())))
	}
	return v4, v6
}

func checkSnapshotDiff(t *testing.T) {
	dir := t.TempDir()
	root, err := os.OpenRoot(dir)
	if err != nil {
		t.Fatal(err)
	}
	defer root.Close()
	const base = `{"version":2,"rules":[{"domain_suffix":["probe.test","move.test"],"domain_regex":"^ok$"}]}`
	const valid = `{"version":2,"rules":[{"domain_suffix":"PROBE.test","domain":["MOVE.test","move.test","new.test"],"domain_regex":"^ok$"}]}`
	pin := fixture("geosite:test", []byte(base), 3, "probe.test")
	pin.regex = []string{"^ok$"}
	next := pin
	next.Version = strings.Repeat("b", 40)
	write := func(src source, body string) {
		t.Helper()
		path := filepath.Join(dir, src.sourcePath())
		if err := os.MkdirAll(filepath.Dir(path), 0700); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(path, []byte(body), 0600); err != nil {
			t.Fatal(err)
		}
	}
	write(pin, base)
	if _, err := compareSnapshot(root, pin, next.Version); err == nil {
		t.Fatal("accepted absent candidate")
	}
	write(next, valid)
	report, err := compareSnapshot(root, pin, next.Version)
	if err != nil {
		t.Fatal(err)
	}
	for _, want := range []string{
		"count=3->4", `domain=0->2 +2["move.test" "new.test"] -0`,
		`domain_suffix=2->1 +0 -1["move.test"]`, "domain_regex=1->1 +0 -0",
	} {
		if !strings.Contains(report, want) {
			t.Fatalf("missing %q in %s", want, report)
		}
	}
	bad := pin
	bad.SHA256 = strings.Repeat("0", 64)
	if report, err := compareSnapshot(root, bad, next.Version); err == nil || report != "" {
		t.Fatal("accepted unpinned base")
	}
	for _, body := range []string{
		strings.Replace(valid, "^ok$", ".*", 1),
		strings.Replace(valid, `,"domain_regex":"^ok$"`, "", 1),
		strings.Replace(valid, "PROBE", "missing", 1),
		strings.Replace(valid, "2", "3", 1),
		strings.Replace(valid, "2", `2,"version":2`, 1),
		valid + "{}",
	} {
		write(next, body)
		if report, err := compareSnapshot(root, pin, next.Version); err == nil || report != "" {
			t.Fatalf("accepted invalid candidate %s", body)
		}
	}
	t.Run("reordered expressions still fail", func(t *testing.T) {
		original := strings.Replace(base, `"^ok$"`, `["^a$","^b$"]`, 1)
		reordered := strings.Replace(valid, `"^ok$"`, `["^b$","^a$"]`, 1)
		src := fixture(pin.ID, []byte(original), 4, pin.probe)
		src.regex = []string{"^a$", "^b$"}
		write(src, original)
		write(next, reordered)
		report, err := compareSnapshot(root, src, next.Version)
		if report != "" || !errors.Is(err, ErrInvalid) || !strings.Contains(err.Error(), "rejected domain_regex order [2 1]") ||
			!strings.Contains(err.Error(), "count=4->5") || src.regex[0] != "^a$" {
			t.Fatalf("unexpected permutation result: %q, %v", report, err)
		}
		for _, invalid := range []string{
			strings.Replace(reordered, "^a$", "^b$", 1),
			strings.Replace(reordered, "^a$", ".*", 1),
			strings.Replace(reordered, "PROBE", "missing", 1),
			strings.Replace(reordered, "2", `2,"version":2`, 1),
		} {
			write(next, invalid)
			report, err := compareSnapshot(root, src, next.Version)
			if report != "" || !errors.Is(err, ErrInvalid) || strings.Contains(err.Error(), "diagnostic") {
				t.Fatalf("unexpected invalid result: %q, %v", report, err)
			}
		}
	})
	v4, v6 := addressCounts([]string{"8.8.8.128/25", "8.8.8.0/25", "8.8.8.0/24", "8.8.9.0/32", "2001:db8::/32", "2001:db8:1::/48"})
	if v4.String() != "257" || v6.String() != "79228162514264337593543950336" {
		t.Fatalf("overlapping prefixes: v4=%s v6=%s", v4, v6)
	}
}
