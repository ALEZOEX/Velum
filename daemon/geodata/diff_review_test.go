//go:build geo_review

package geodata

import (
	"bytes"
	"cmp"
	"crypto/sha256"
	"encoding/json"
	"errors"
	"fmt"
	"io"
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
	// Set VELUM_GEO_SUMMARY=1 for IDs and counts only, without sample data.
	summary := os.Getenv("VELUM_GEO_SUMMARY") == "1"
	if !summary {
		t.Logf("base=%s candidate=%s files=%d", Version, revision, len(catalog))
	}
	rejected := 0
	for _, pin := range catalog {
		report, err := compareSnapshot(root, pin, revision)
		if err != nil {
			rejected++
			var reason *regexRejection
			switch {
			case !summary:
				t.Errorf("%s: %v", pin.ID, err)
			case errors.As(err, &reason):
				t.Errorf("%s %s", pin.ID, reason.summary)
			default:
				t.Errorf("%s invalid", pin.ID)
			}
			continue
		}
		if !summary {
			t.Log(report)
		}
	}
	t.Logf("files=%d accepted=%d rejected=%d", len(catalog), len(catalog)-rejected, rejected)
}

type regexRejection struct {
	cause           error
	summary, detail string
}

func (e *regexRejection) Error() string {
	return fmt.Sprintf("%v: rejected domain_regex %s%s", e.cause, e.summary, e.detail)
}

func (e *regexRejection) Unwrap() error { return e.cause }

func compareSnapshot(root *os.Root, pin source, revision string) (string, error) {
	base, err := readSnapshot(root, pin)
	if err != nil {
		return "", fmt.Errorf("base: %w", err)
	}
	before, err := pin.parse(base)
	if err != nil {
		return "", fmt.Errorf("base: %w", err)
	}

	// Unknown revisions must preserve the baseline order. A reviewed snapshot
	// uses its own exact pins. Never infer or approve metadata from those bytes.
	next := source{Entry: Entry{ID: pin.ID, Version: revision}, probe: pin.probe, regex: pin.regex}
	if revision == candidateVersion {
		i := slices.IndexFunc(candidateCatalog[:], func(s source) bool { return s.ID == pin.ID })
		if i < 0 || candidateCatalog[i].Version != revision || !candidateCatalog[i].validPin() {
			return "", ErrUnknown
		}
		next = candidateCatalog[i]
	}
	data, err := readSnapshot(root, next)
	if err != nil {
		return "", fmt.Errorf("candidate: %w", err)
	}
	report, err := candidateReport(pin, next, base, data, before)
	if revision == candidateVersion || !errors.Is(err, ErrInvalid) || !strings.HasPrefix(pin.ID, "geosite:") {
		return report, err
	}

	// Only inspect rejected input. Never compile an unknown expression or
	// return a successful review from this branch.
	expressions, duplicates, ok := rejectedRegex(base, data, pin)
	if !ok {
		return "", err
	}
	var order []int
	added := 0
	for _, expr := range expressions {
		if index := slices.Index(pin.regex, expr); index >= 0 {
			order = append(order, index+1)
		} else {
			added++
		}
	}
	removed := len(pin.regex) - len(order)
	if added != 0 || removed != 0 || duplicates != 0 {
		return "", &regexRejection{cause: err, summary: fmt.Sprintf("changed added=%d removed=%d duplicates=%d", added, removed, duplicates)}
	}
	if slices.Equal(expressions, pin.regex) {
		return "", err
	}
	// Only a permutation of trusted expressions can reach the strict retry.
	next.regex = expressions
	detail, retryErr := candidateReport(pin, next, base, data, before)
	if retryErr != nil {
		return "", err
	}
	return "", &regexRejection{cause: err, summary: fmt.Sprintf("order %v", order), detail: " (diagnostic only): " + detail}
}

// Reuse the strict schema and limits, treating regex strings as opaque data.
// A malformed file or missing probe must not be attributed to regex changes.
func rejectedRegex(base, data []byte, pin source) ([]string, int, bool) {
	p := parser{dec: json.NewDecoder(bytes.NewReader(data)), id: pin.ID}
	p.dec.UseNumber()
	duplicates := 0
	rule := func(name string) bool {
		if name != "domain_regex" {
			return p.rule(name)
		}
		start := p.read
		ok := p.values(&p.set.DomainRegex, func(v string) string { return v })
		duplicates = p.read - start - len(p.set.DomainRegex)
		return ok
	}
	if !p.object(func(name string) bool {
		if name != "rules" {
			return p.field(name)
		}
		return p.token(json.Delim('[')) && p.object(rule) && p.token(json.Delim(']'))
	}) || !p.version || !slices.Contains(p.set.DomainSuffix, pin.probe) {
		return nil, 0, false
	}
	if _, err := p.dec.Token(); err != io.EOF || !sameFormat(base, data) {
		return nil, 0, false
	}
	return p.set.DomainRegex, duplicates, true
}

func sameFormat(base, data []byte) bool {
	var oldHeader, newHeader struct{ Version int }
	return json.Unmarshal(base, &oldHeader) == nil && json.Unmarshal(data, &newHeader) == nil && oldHeader == newHeader
}

func candidateReport(pin, next source, base, data []byte, before Set) (string, error) {
	// Count with the same strict field handlers and normalization as Parse.
	// Then run the complete parser, including EOF, probe and regex checks.
	p := parser{dec: json.NewDecoder(bytes.NewReader(data)), id: next.ID, regex: next.regex}
	p.dec.UseNumber()
	if !p.object(p.field) {
		return "", fmt.Errorf("candidate: %w", ErrInvalid)
	}
	if next.Version != candidateVersion {
		next.Count, next.Size, next.SHA256 = p.count, len(data), fmt.Sprintf("%x", sha256.Sum256(data))
	}
	after, err := next.parse(data)
	if err != nil {
		return "", fmt.Errorf("candidate: %w", err)
	}
	// Both files are now strictly validated. Even a supported format change
	// requires independent review.
	if !sameFormat(base, data) {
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
	if _, err := compareSnapshot(root, pin, candidateVersion); !errors.Is(err, ErrUnknown) {
		t.Fatalf("unknown dataset in reviewed snapshot: %v", err)
	}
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
	t.Run("regex changes are counted without logging expressions", func(t *testing.T) {
		for _, tc := range []struct{ body, want string }{
			{strings.Replace(valid, "^ok$", "[private", 1), "changed added=1 removed=1 duplicates=0"},
			{strings.Replace(valid, `"^ok$"`, `["^ok$","private"]`, 1), "changed added=1 removed=0 duplicates=0"},
			{strings.Replace(valid, `,"domain_regex":"^ok$"`, "", 1), "changed added=0 removed=1 duplicates=0"},
			{strings.Replace(valid, `"^ok$"`, `["^ok$","^ok$"]`, 1), "changed added=0 removed=0 duplicates=1"},
		} {
			write(next, tc.body)
			report, err := compareSnapshot(root, pin, next.Version)
			var rejection *regexRejection
			if report != "" || !errors.Is(err, ErrInvalid) || !errors.As(err, &rejection) || rejection.summary != tc.want ||
				strings.Contains(err.Error(), "private") || strings.Contains(err.Error(), "^ok$") {
				t.Fatalf("unexpected regex result: %q, %v", report, err)
			}
		}
		changed := strings.Replace(valid, "^ok$", "private", 1)
		for _, malformed := range []string{
			changed + "{}",
			strings.Replace(changed, "PROBE", "missing", 1),
			strings.Replace(changed, "2", "3", 1),
			strings.Replace(changed, "2", `2,"version":2`, 1),
			strings.Replace(changed, "domain_regex", "DOMAIN_REGEX", 1),
		} {
			write(next, malformed)
			_, err := compareSnapshot(root, pin, next.Version)
			var rejection *regexRejection
			if !errors.Is(err, ErrInvalid) || errors.As(err, &rejection) {
				t.Fatalf("misclassified invalid input: %v", err)
			}
		}
	})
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
