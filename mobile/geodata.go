package main

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"io"
	"path/filepath"

	"velum/daemon/geodata"
)

// The directory comes from Android's private storage. Flutter supplies
// only an empty object (list) or a single catalog identifier (update).
func manageGeodata(ctx context.Context, directory string, body []byte) ([]byte, error) {
	if !filepath.IsAbs(directory) || len(body) > 256 {
		return nil, geodata.ErrInvalid
	}
	dec := json.NewDecoder(bytes.NewReader(body))
	if tok, err := dec.Token(); err != nil || tok != json.Delim('{') {
		return nil, geodata.ErrInvalid
	}
	var id string
	if dec.More() {
		if key, err := dec.Token(); err != nil || key != "id" {
			return nil, geodata.ErrInvalid
		}
		value, err := dec.Token()
		var ok bool
		if id, ok = value.(string); err != nil || !ok {
			return nil, geodata.ErrInvalid
		}
	}
	if tok, err := dec.Token(); err != nil || tok != json.Delim('}') {
		return nil, geodata.ErrInvalid
	}
	if _, err := dec.Token(); err != io.EOF {
		return nil, geodata.ErrInvalid
	}
	return geodata.Manage(ctx, geoDir(directory), id)
}

// Only the app supplies the private base directory. The offline request
// cannot select the download path, even when it contains just an ID.
func importGeodata(ctx context.Context, directory string, body []byte) ([]byte, error) {
	if !filepath.IsAbs(directory) || len(body) < 2 || len(body) > geodata.MaxImportRequest {
		return nil, geodata.ErrInvalid
	}
	return geodata.ImportRequest(ctx, geoDir(directory), body)
}

func geoDir(directory string) string { return filepath.Join(directory, "geo") }

// JNI returns ASCII JSON. Never expose a filesystem path or an upstream error.
func geodataResponse(result []byte, err error) string {
	switch {
	case err == nil:
		return string(result)
	case errors.Is(err, geodata.ErrCache):
		return `{"error":"cache"}`
	case errors.Is(err, geodata.ErrIntegrity):
		return `{"error":"integrity"}`
	case errors.Is(err, geodata.ErrInvalid):
		return `{"error":"invalid"}`
	case errors.Is(err, geodata.ErrDownload):
		return `{"error":"download"}`
	case errors.Is(err, context.DeadlineExceeded):
		return `{"error":"timeout"}`
	default:
		return `{"error":"unavailable"}`
	}
}
