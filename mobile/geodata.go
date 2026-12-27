package main

import (
	"context"
	"errors"
	"path/filepath"

	"velum/daemon/geodata"
)

// The directory comes from Android's private storage. Flutter supplies
// an optional revision plus a catalog identifier for updates.
func manageGeodata(ctx context.Context, directory string, body []byte) ([]byte, error) {
	if !filepath.IsAbs(directory) {
		return nil, geodata.ErrInvalid
	}
	id, revision, err := geodata.DecodeManageRequest(body)
	if err != nil {
		return nil, err
	}
	return geodata.ManageRevision(ctx, geoDir(directory), id, revision)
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
