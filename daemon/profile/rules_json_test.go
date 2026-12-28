package profile_test

import (
	"encoding/json"
	"strings"
	"testing"

	"velum/daemon/profile"
)

func TestConnectionRuleJSON(t *testing.T) {
	const fields = `"type":"domainExact","value":"example.org","action":"proxy"`
	const rule = "{" + fields + "}"
	// Desktop ConnectRequest and Android parseRequest pass the original bytes
	// to this check after typed decoding has already merged repeated fields.
	for _, tc := range []struct {
		name     string
		settings string
		valid    bool
	}{
		{"legacy", `{}`, true},
		{"empty", `{"rules":[]}`, true},
		{"duplicate routeMode", `{"routeMode":"global","routeMode":"rules"}`, false},
		{"case routeMode", `{"RouteMode":"global"}`, false},
		{"null routeMode", `{"routeMode":null}`, false},
		{"ordered rules", `{"rules":[` + rule + `,{"action":"direct","value":"example.net","type":"domainExact"}]}`, true},
		{"duplicate rules", `{"rules":[` + rule + `],"rules":[]}`, false},
		{"case rules", `{"Rules":[]}`, false},
		{"over limit", `{"rules":[` + strings.Repeat(rule+",", 500) + rule + `]}`, false},
		{"null rules", `{"rules":null}`, false},
		{"null element", `{"rules":[` + rule + `,null]}`, false},
	} {
		t.Run(tc.name, func(t *testing.T) {
			checkRuleSettings(t, tc.settings, tc.valid)
		})
	}

	for _, tc := range []struct {
		name     string
		ruleJSON string
	}{
		{"extra field", `"type":"domainExact","value":"example.org","action":"proxy","extra":true`},
		{"duplicate type", `"type":"domainExact",` + fields},
		{"duplicate value", `"val\u0075e":"example.net",` + fields},
		{"duplicate action", `"action":"direct",` + fields},
		{"case type", `"Type":"domainExact","value":"example.org","action":"proxy"`},
		{"case value", `"VALUE":"example.net","type":"domainExact","action":"proxy"`},
		{"case action", `"Action":"direct","type":"domainExact","value":"example.org"`},
		{"missing type", `"value":"example.org","action":"proxy"`},
		{"missing value", `"type":"domainExact","action":"proxy"`},
		{"missing action", `"type":"domainExact","value":"example.org"`},
		{"null type", `"type":null,"value":"example.org","action":"proxy"`},
		{"null value", `"value":null,"type":"domainExact","action":"proxy"`},
		{"null action", `"action":null,"type":"domainExact","value":"example.org"`},
	} {
		t.Run(tc.name, func(t *testing.T) {
			checkRuleSettings(t, `{"rules":[`+rule+`,{`+tc.ruleJSON+`}]}`, false)
		})
	}
}

func checkRuleSettings(t *testing.T, settings string, want bool) {
	t.Helper()
	body := []byte(`{"uri":"test","settings":` + settings + `}`)
	var request struct {
		Settings profile.ConnectionSettings `json:"settings"`
	}
	if err := json.Unmarshal(body, &request); err != nil {
		t.Fatal(err)
	}
	if got := profile.ValidGeoSelection(body); got != want {
		t.Fatalf("ValidGeoSelection(%s) = %t, want %t", body, got, want)
	}
}
