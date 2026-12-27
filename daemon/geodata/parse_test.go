package geodata

import (
	"crypto/sha256"
	"encoding/json"
	"errors"
	"fmt"
	"reflect"
	"regexp"
	"slices"
	"strings"
	"testing"
)

// Use an isolated synthetic pin to exercise validation after the digest check.
func fixture(id string, body []byte, count int, probe string) source {
	current, _ := lookup(id)
	return source{Entry{id, Version, fmt.Sprintf("%x", sha256.Sum256(body)), len(body), count}, probe, current.regex}
}

func TestParse(t *testing.T) {
	entry, ok := Lookup("geosite:telegram")
	if !ok {
		t.Fatal("no metadata")
	}
	for _, test := range []struct {
		name, id string
		data     []byte
		want     error
	}{
		{"unknown", "../geoip:ru", nil, ErrUnknown},
		{"wrong case", "GeoSite:telegram", nil, ErrUnknown},
		{"empty", entry.ID, nil, ErrIntegrity},
		{"wrong hash", entry.ID, make([]byte, entry.Size), ErrIntegrity},
		{"oversize", entry.ID, make([]byte, MaxSize+1), ErrIntegrity},
	} {
		t.Run(test.name, func(t *testing.T) {
			set, err := Parse(test.id, test.data)
			if !errors.Is(err, test.want) || !reflect.DeepEqual(set, Set{}) {
				t.Fatalf("result %#v, error %v", set, err)
			}
		})
	}
}

func TestParseNormalized(t *testing.T) {
	for _, test := range []struct {
		name, id, probe, body string
		want                  Set
	}{
		{"domains", "geosite:test", "test.org", `{"rules":[{"domain":"A.TEST","domain_suffix":["test.org","TEST.ORG"]}],"version":2}`, Set{Domain: []string{"a.test"}, DomainSuffix: []string{"test.org"}}},
		{"networks", "geoip:test", "8.8.8.0/24", `{"version":3,"rules":[{"ip_cidr":["8.8.8.0/24","2001:DB8:0:0::/32"]}]}`, Set{IPCIDR: []string{"8.8.8.0/24", "2001:db8::/32"}}},
	} {
		t.Run(test.name, func(t *testing.T) {
			data := []byte(test.body)
			src := fixture(test.id, data, 2, test.probe)
			got, err := src.parse(data)
			if err != nil || !reflect.DeepEqual(got, test.want) {
				t.Fatalf("got %#v, %v", got, err)
			}
			src.Count++
			if _, err := src.parse(data); !errors.Is(err, ErrInvalid) {
				t.Fatal("wrong normalized count accepted")
			}
		})
	}
}

func TestParseInvalid(t *testing.T) {
	const valid = `{"version":2,"rules":[{"domain_suffix":["test.org"]}]}`
	rule := func(extra string) string { return strings.Replace(valid, `["test.org"]`, `["test.org"],`+extra, 1) }
	for _, test := range []struct{ name, body string }{
		{"missing version", `{"rules":[{"domain_suffix":"test.org"}]}`},
		{"float version", strings.Replace(valid, "2", "2.0", 1)},
		{"unknown version", strings.Replace(valid, "2", "4", 1)},
		{"duplicate version", strings.Replace(valid, "2", `2,"version":2`, 1)},
		{"unknown key", strings.Replace(valid, "2", `2,"tag":"x"`, 1)},
		{"duplicate field", rule(`"domain_suffix":"test.org"`)},
		{"wrong case", rule(`"Domain":["x.org"]`)},
		{"unsupported predicate", rule(`"domain_regex":"^.*$"`)},
		{"negation", rule(`"invert":true`)},
		{"action", rule(`"action":"route"`)},
		{"mixed", rule(`"ip_cidr":["1.1.1.0/24"]`)},
		{"wrong type", rule(`"domain":42`)},
		{"null", rule(`"domain":null`)},
		{"empty list", rule(`"domain":[]`)},
		{"missing probe", strings.Replace(valid, "test.org", "test.net", 1)},
		{"empty rules", `{"version":2,"rules":[]}`},
		{"empty object", `{"version":2,"rules":[{}]}`},
		{"additional rule", strings.Replace(valid, "}]", "},{}]", 1)},
		{"too many raw entries", strings.Replace(valid, `"test.org"`, strings.Repeat(`"test.org",`, MaxRules)+`"test.org"`, 1)},
		{"trailing data", valid + "{}"},
		{"truncated", valid[:len(valid)-1]},
	} {
		t.Run(test.name, func(t *testing.T) {
			data := []byte(test.body)
			got, err := fixture("geosite:test", data, 1, "test.org").parse(data)
			if !errors.Is(err, ErrInvalid) || !reflect.DeepEqual(got, Set{}) {
				t.Fatalf("returned partial set or wrong error: %#v %v", got, err)
			}
		})
	}
	if _, err := fixture("geoip:test", []byte(valid), 1, "test.org").parse([]byte(valid)); !errors.Is(err, ErrInvalid) {
		t.Fatal("a GeoSite predicate was accepted in GeoIP")
	}
}

func TestEpicGames(t *testing.T) {
	for _, test := range []struct {
		name, id string
		regex    []string
		ok       bool
	}{
		{"pinned", "geosite:epicgames", epicRegex[:], true},
		{"other list", "geosite:steam", epicRegex[:], false},
		{"missing", "geosite:epicgames", nil, false},
		{"subset", "geosite:epicgames", epicRegex[:2], false},
		{"unapproved", "geosite:epicgames", []string{".*", epicRegex[1], epicRegex[2]}, false},
		{"extra", "geosite:epicgames", append(slices.Clone(epicRegex[:]), ".*"), false},
	} {
		t.Run(test.name, func(t *testing.T) {
			rule, err := json.Marshal(Set{DomainSuffix: []string{"epicgames.com"}, DomainRegex: test.regex})
			if err != nil {
				t.Fatal(err)
			}
			data := []byte(fmt.Sprintf(`{"version":2,"rules":[%s]}`, rule))
			got, err := fixture(test.id, data, 1+len(test.regex), "epicgames.com").parse(data)
			if (err == nil) != test.ok || test.ok && !slices.Equal(got.DomainRegex, epicRegex[:]) {
				t.Fatalf("regex %v, error %v", got.DomainRegex, err)
			}
		})
	}
}

func TestRejectedNamesAndCIDRs(t *testing.T) {
	for _, v := range []string{"", "*.org", "localhost.", "a..b", "127.0.0.1", "a/b", "a@b", "-a", "a-", "a_1", "a\x00b", "а.б", strings.Repeat("x", 64) + ".org", strings.Repeat("a.", 127) + "a"} {
		if got := domain(v); got != "" {
			t.Errorf("accepted domain %q", got)
		}
	}
	for _, v := range []string{"", "1.1.1.1", "0.0.0.0/0", "::/0", "10.0.0.0/8", "127.0.0.1/32", "2001:db8::1/32", "1.1.1.1/24", "::ffff:1.1.1.1/128", "fe80::/10", "ff00::/8", "x/32"} {
		if got := cidr(v); got != "" {
			t.Errorf("accepted prefix %q", got)
		}
	}
}

func TestApprovedExpressionsStayBoundToDataset(t *testing.T) {
	for _, src := range catalog {
		id, expressions := src.ID, src.regex
		if len(expressions) == 0 {
			continue
		}
		t.Run(id, func(t *testing.T) {
			check := func(target string, regex []string, want error) {
				t.Helper()
				rule := Set{DomainSuffix: []string{"fixture.test"}, DomainRegex: regex}
				data, err := json.Marshal(map[string]any{"version": 3, "rules": []Set{rule}})
				if err != nil {
					t.Fatal(err)
				}
				_, err = fixture(target, data, 1+len(regex), "fixture.test").parse(data)
				if !errors.Is(err, want) {
					t.Fatalf("%s: got %v, want %v", target, err, want)
				}
			}
			check(id, expressions, nil)
			check(id, nil, ErrInvalid)
			check("geosite:telegram", expressions, ErrInvalid)
			changed := slices.Clone(expressions)
			changed[0] = ".*"
			check(id, changed, ErrInvalid)
		})
	}
}

func TestCategoryAdsScalarRegex(t *testing.T) {
	ads, ok := lookup("geosite:category-ads")
	if !ok || len(ads.regex) != 1 {
		t.Fatal("missing category-ads expression")
	}
	win, ok := lookup("geosite:win-spy")
	if !ok || len(win.regex) != 0 {
		t.Fatal("missing win-spy or unexpected regex allowlist")
	}
	// The source encodes its single expression as a JSON string.
	body := []byte(fmt.Sprintf(`{"version":2,"rules":[{"domain_suffix":"doubleclick.net","domain_regex":%q}]}`, ads.regex[0]))
	got, err := fixture(ads.ID, body, 2, "doubleclick.net").parse(body)
	if err != nil || len(got.DomainRegex) != 1 {
		t.Fatal("category-ads scalar expression", err)
	}
	if _, err := fixture(win.ID, body, 2, "doubleclick.net").parse(body); !errors.Is(err, ErrInvalid) {
		t.Fatalf("win-spy accepted a foreign expression: %v", err)
	}
	re := regexp.MustCompile(got.DomainRegex[0])
	for name, want := range map[string]bool{
		"speed.coe.ad.us.prod.hosts.ooklaserver.net":          true,
		"speed.open.ad.europe.prod.hosts.ooklaserver.net":     true,
		"speed.open.ad.a.prod.hosts.ooklaserver.net":          false,
		"speed.open.ad.us.prod.hosts.ooklaserver.net.example": false,
		"x.speed.coe.ad.us.prod.hosts.ooklaserver.net":        false,
	} {
		if re.MatchString(name) != want {
			t.Errorf("unexpected category-ads match result for %q", name)
		}
	}
}
