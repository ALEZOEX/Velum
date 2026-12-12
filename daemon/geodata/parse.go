package geodata

import (
	"bytes"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"io"
	"net/netip"
	"regexp"
	"slices"
	"strings"
)

// Set is one validated headless rule for an inline sing-box rule_set.
// Each successful call yields slices owned by its caller.
type Set struct {
	Domain       []string `json:"domain,omitempty"`
	DomainSuffix []string `json:"domain_suffix,omitempty"`
	DomainRegex  []string `json:"domain_regex,omitempty"`
	IPCIDR       []string `json:"ip_cidr,omitempty"`
}

// Parse verifies original, unmodified source bytes, including their catalog
// digest. This also supports platforms that own their cache outside Go.
func Parse(id string, data []byte) (Set, error) {
	src, ok := lookup(id)
	if !ok {
		return Set{}, ErrUnknown
	}
	return src.parse(data)
}

func (s source) parse(data []byte) (Set, error) {
	if len(data) == 0 || len(data) > MaxSize || len(data) != s.Size {
		return Set{}, ErrIntegrity
	}
	digest := sha256.Sum256(data)
	if hex.EncodeToString(digest[:]) != s.SHA256 {
		return Set{}, ErrIntegrity
	}
	p := parser{dec: json.NewDecoder(bytes.NewReader(data)), id: s.ID}
	p.dec.UseNumber()
	if !p.object(p.field) || !p.version || p.count == 0 || p.count != s.Count {
		return Set{}, ErrInvalid
	}
	if _, err := p.dec.Token(); err != io.EOF {
		return Set{}, ErrInvalid
	}
	if !slices.Equal(p.set.DomainRegex, approvedRegex[p.id]) {
		return Set{}, ErrInvalid
	}
	if !slices.Contains(p.set.IPCIDR, s.probe) && !slices.Contains(p.set.DomainSuffix, s.probe) {
		return Set{}, ErrInvalid
	}
	return p.set, nil
}

type parser struct {
	dec         *json.Decoder
	id          string
	version     bool
	read, count int
	set         Set
}

// Decode the exact schema, including member spelling and uniqueness. Ordinary
// struct decoding would silently merge duplicates and ignore case.
func (p *parser) object(accept func(string) bool) bool {
	if !p.token(json.Delim('{')) {
		return false
	}
	seen := make(map[string]bool)
	for p.dec.More() {
		key, err := p.dec.Token()
		name, ok := key.(string)
		if err != nil || !ok || seen[name] || !accept(name) {
			return false
		}
		seen[name] = true
	}
	return p.token(json.Delim('}'))
}

func (p *parser) token(want any) bool {
	tok, err := p.dec.Token()
	return err == nil && tok == want
}

func (p *parser) field(name string) bool {
	switch name {
	case "version":
		v, err := p.dec.Token()
		p.version = err == nil && (v == json.Number("2") || v == json.Number("3"))
		return p.version
	case "rules":
		// All pinned datasets have precisely one default rule. Refuse to
		// flatten arbitrary rule groups whose matching semantics may differ.
		return p.token(json.Delim('[')) && p.object(p.rule) && p.token(json.Delim(']'))
	}
	return false
}

var epicRegex = [...]string{
	`^epicgames-download\d\.akamaized\.net$`,
	`^cdn\d-epicgames-\d+\.file\.myqcloud\.com$`,
	`^epicgames-download\d-\d+\.file\.myqcloud\.com$`,
}

// Exact, ordered per-dataset allowlist. Reject new expressions, missing
// expressions and expressions transplanted from another dataset.
var googleRegex = []string{
	`^r+[0-9]+(---|\.)sn-(2x3|ni5|j5o)\w{5}\.xn--ngstr-lra8j\.com$`,
	`^r+[0-9]+(---|\.)sn-(2x3|ni5|j5o)\w{5}\.googlevideo\.com$`,
}
var approvedRegex = map[string][]string{
	"geosite:epicgames":   epicRegex[:],
	"geosite:google":      googleRegex,
	"geosite:google-play": googleRegex,
	"geosite:openai":      {`^chatgpt-async-webps-prod-\S+-\d+\.webpubsub\.azure\.com$`},
	"geosite:netflix": {
		`(^|\.)apiproxy-device-prod-nlb-.+\.amazonaws\.com$`,
		`(^|\.)apiproxy-website-nlb-prod-.+\.amazonaws\.com$`,
		`(^|\.)dualstack\.apiproxy-.+\.amazonaws\.com$`,
		`(^|\.)dualstack\.ichnaea-web-.+\.amazonaws\.com$`,
	},
}

func (p *parser) rule(name string) bool {
	if strings.HasPrefix(p.id, "geoip:") {
		return name == "ip_cidr" && p.values(&p.set.IPCIDR, cidr)
	}
	switch name {
	case "domain":
		return p.values(&p.set.Domain, domain)
	case "domain_suffix":
		return p.values(&p.set.DomainSuffix, domain)
	case "domain_regex":
		allowed, ok := approvedRegex[p.id]
		if !ok {
			return false
		}
		return p.values(&p.set.DomainRegex, func(v string) string {
			i := len(p.set.DomainRegex)
			if i >= len(allowed) || v != allowed[i] {
				return ""
			}
			if _, err := regexp.Compile(v); err != nil {
				return ""
			}
			return v
		})
	}
	return false
}

func (p *parser) values(out *[]string, normalize func(string) string) bool {
	first, err := p.dec.Token()
	if err != nil {
		return false
	}
	array := first == json.Delim('[')
	seen := make(map[string]bool)
	for !array || p.dec.More() {
		p.read++
		if p.read > MaxRules {
			return false
		}
		if array {
			first, err = p.dec.Token()
		}
		value, ok := first.(string)
		if err != nil || !ok {
			return false
		}
		value = normalize(value)
		if value == "" {
			return false
		}
		if !seen[value] {
			p.count++
			seen[value] = true
			*out = append(*out, value)
		}
		if !array {
			return true
		}
	}
	return len(*out) > 0 && p.token(json.Delim(']'))
}

func cidr(v string) string {
	prefix, err := netip.ParsePrefix(v)
	ip := prefix.Addr()
	if err != nil || prefix.Bits() == 0 || prefix != prefix.Masked() || ip.Is4In6() ||
		!ip.IsGlobalUnicast() || ip.IsPrivate() {
		return ""
	}
	return prefix.String()
}

func domain(v string) string {
	if len(v) == 0 || len(v) > 253 {
		return ""
	}
	// The catalog contains ASCII, including punycode. Reject ambiguous
	// Unicode mappings, wildcard syntax and numeric IP literals.
	letter := false
	for _, label := range strings.Split(v, ".") {
		if len(label) == 0 || len(label) > 63 || label[0] == '-' || label[len(label)-1] == '-' {
			return ""
		}
		for i := 0; i < len(label); i++ {
			c := label[i]
			switch {
			case c >= 'a' && c <= 'z' || c >= 'A' && c <= 'Z':
				letter = true
			case c >= '0' && c <= '9' || c == '-':
			default:
				return ""
			}
		}
	}
	if !letter {
		return ""
	}
	return strings.ToLower(v)
}
