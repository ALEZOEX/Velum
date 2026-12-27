package profile_test

import (
	"reflect"
	"testing"

	"velum/daemon/profile"
)

func TestTypedSingleLabelSelectors(t *testing.T) {
	for _, suffix := range []string{"ru", "su", "lan", "local", "moscow", "xn--p1ai", "xn--80adxhks", "xn--p1acf"} {
		t.Run(suffix, func(t *testing.T) {
			host := "private." + suffix
			settings := profile.ConnectionSettings{RouteMode: "rules", Rules: []profile.RouteRule{
				{Type: "domainExact", Value: "LOCALHOST", Action: "direct"},
				{Type: "domainExact", Value: host, Action: "block"},
				{Type: "domain", Value: suffix, Action: "direct"},
			}}
			cfg, err := profile.BuildConfigWithOutbound(map[string]any{"tag": "proxy"}, true, "", settings)
			if err != nil {
				t.Fatal(err)
			}
			check := func(section string, offset int, dest, direct string) {
				t.Helper()
				got := cfg[section].(map[string]any)["rules"].([]any)[offset:]
				want := []any{
					map[string]any{"domain": []string{"localhost"}, "action": "route", dest: direct},
					map[string]any{"domain": []string{host}, "action": "reject"},
					map[string]any{"domain_suffix": []string{suffix}, "action": "route", dest: direct},
				}
				if !reflect.DeepEqual(got, want) {
					t.Errorf("%s: got %#v, want %#v", section, got, want)
				}
			}
			check("route", 2, "outbound", "direct")
			check("dns", 0, "server", "direct-dns")
			for _, name := range []string{suffix, "." + suffix, "localhost"} {
				if profile.ApplyExclusions(cfg, []string{name}) == nil {
					t.Errorf("accepted exclusion %q", name)
				}
			}
		})
	}
}

func TestRejectUnexpectedSingleLabels(t *testing.T) {
	for kind, values := range map[string][]string{
		"domain":      {"localhost", ".ru", "ru.", "..ru", ".xn--p1ai", "*.ru", "123", "456.123", "example", "com", "xn--", "xn--fake", "xn--80adxhKs", "ru\n"},
		"domainExact": {"ru", "local", "xn--p1ai", ".localhost", "localhost.", "example", "123"},
	} {
		for _, value := range values {
			settings := profile.ConnectionSettings{RouteMode: "rules", Rules: []profile.RouteRule{{Type: kind, Value: value, Action: "direct"}}}
			if _, err := profile.BuildConfigWithOutbound(map[string]any{"tag": "proxy"}, true, "", settings); err == nil {
				t.Errorf("accepted %s %q", kind, value)
			}
		}
	}
}
