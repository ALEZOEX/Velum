package geodata

import (
	"bytes"
	"encoding/json"
	"io"
)

// MaxManageRequest bounds both desktop and JNI inventory/update envelopes.
const MaxManageRequest = 256

// DecodeManageRequest rejects ambiguous selectors, including duplicate keys,
// null and non-string values. Desktop callers additionally require a POST id.
func DecodeManageRequest(body []byte) (id, revision string, err error) {
	if len(body) > MaxManageRequest {
		return "", "", ErrInvalid
	}
	p := parser{dec: json.NewDecoder(bytes.NewReader(body))}
	if !p.object(func(name string) bool {
		tok, err := p.dec.Token()
		v, ok := tok.(string)
		if err != nil || !ok {
			return false
		}
		switch name {
		case "id":
			id = v
		case "revision":
			revision = v
		default:
			return false
		}
		return true
	}) {
		return "", "", ErrInvalid
	}
	if _, err := p.dec.Token(); err != io.EOF {
		return "", "", ErrInvalid
	}
	return id, revision, nil
}
