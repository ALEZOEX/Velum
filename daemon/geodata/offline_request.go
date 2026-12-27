package geodata

import (
	"bytes"
	"context"
	"encoding/base64"
	"encoding/json"
	"io"
	"strings"
)

// MaxImportRequest allows one padded base64 source and its JSON envelope.
const MaxImportRequest = ((MaxSize+2)/3)*4 + 128

// ImportRequest accepts a catalog ID, original source bytes and optional revision.
// Both JNI and the desktop API bound the body before passing it here.
func ImportRequest(ctx context.Context, dir string, body []byte) ([]byte, error) {
	if len(body) == 0 || len(body) > MaxImportRequest {
		return nil, ErrInvalid
	}
	if err := ctx.Err(); err != nil {
		return nil, err
	}

	var id, data, revision string
	p := parser{dec: json.NewDecoder(bytes.NewReader(body))}
	if !p.object(func(name string) bool {
		switch name {
		case "id":
			return p.dec.Decode(&id) == nil
		case "revision":
			tok, err := p.dec.Token()
			var ok bool
			revision, ok = tok.(string)
			return err == nil && ok
		case "data":
			return p.dec.Decode(&data) == nil
		default:
			return false
		}
	}) || id == "" || data == "" {
		return nil, ErrInvalid
	}
	if _, err := p.dec.Token(); err != io.EOF {
		return nil, ErrInvalid
	}

	targets, _ := revisionCatalog(revision)
	target, ok := findSource(targets, id)
	if !ok {
		return nil, ErrUnknown
	}
	// Strict checks unused padding bits but still ignores line breaks.
	if len(data)%4 != 0 || strings.ContainsAny(data, "\r\n") {
		return nil, ErrInvalid
	}
	if !target.validPin() || len(data) != base64.StdEncoding.EncodedLen(target.Size) {
		return nil, ErrIntegrity
	}
	raw, err := base64.StdEncoding.Strict().DecodeString(data)
	if err != nil {
		return nil, ErrInvalid
	}
	if len(raw) != target.Size {
		return nil, ErrIntegrity
	}
	// Import verifies the digest and schema before opening the cache.
	return importRevision(ctx, dir, id, revision, raw)
}
