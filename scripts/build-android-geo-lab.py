#!/usr/bin/env python3
"""Stage sources only for the disposable, isolated Android Geo test guest."""
import argparse
import hashlib
import json
from pathlib import Path
import runpy


ROOT = Path(__file__).resolve().parents[1]
# Reuse the private git archive allowlist without invoking the HY2 overlay or build.
stage_sources = runpy.run_path(str(ROOT / 'scripts/build-android-hy2-lab.py'))['stage_sources']

LAB_ROOTS = r'''// Only this client's trust store changes. Failure leaves an empty, non-nil pool.
func geoLabRoots() *x509.CertPool {
	roots := x509.NewCertPool()
	const path = "/data/user/0/app.velum/no_backup/velum-geo-lab.pem"
	const limit = 16 << 10
	info, err := os.Lstat(path)
	if err != nil || !info.Mode().IsRegular() || info.Size() <= 0 || info.Size() > limit {
		return roots
	}
	file, err := os.Open(path)
	if err != nil {
		return roots
	}
	defer file.Close()
	current, err := file.Stat()
	if err != nil || !current.Mode().IsRegular() || !os.SameFile(info, current) {
		return roots
	}
	data, err := io.ReadAll(io.LimitReader(file, limit+1))
	if err != nil || int64(len(data)) != info.Size() {
		return roots
	}
	data = bytes.TrimSpace(data)
	if !bytes.HasPrefix(data, []byte("-----BEGIN CERTIFICATE-----")) ||
		bytes.Count(data, []byte("-----BEGIN")) != 1 {
		return roots
	}
	block, rest := pem.Decode(data)
	if block == nil || block.Type != "CERTIFICATE" || len(block.Headers) != 0 || len(rest) != 0 {
		return roots
	}
	ca, err := x509.ParseCertificate(block.Bytes)
	if err != nil || !ca.IsCA || !bytes.Equal(ca.RawIssuer, ca.RawSubject) || ca.CheckSignatureFrom(ca) != nil {
		return roots
	}
	roots.AddCert(ca)
	return roots
}

'''


def reviewed(path, digest):
    data = path.read_bytes()
    if hashlib.sha256(data).hexdigest() != digest:
        raise ValueError(f'Review the Geo lab overlay after changes to {path.name}')
    return data.decode('utf-8')


def overlay(root):
    package = root / 'daemon/geodata'
    catalog = package / 'catalog.go'
    store = package / 'store.go'
    urls = reviewed(catalog, 'fca723a4ea8c73e9406145579dd6cd526b0e110e3fd61dbec87995ba0c10e02a')
    client = reviewed(store, 'e405f5af7669dacaad66261b0b41cdd3dd37a9792a90932ab2080ac51c849a87')
    urls = urls.replace('raw.githubusercontent.com', 'geo.velum.test')
    client = client.replace('"crypto/tls"', '"crypto/tls"\n\t"crypto/x509"\n\t"encoding/pem"')
    client = client.replace('func downloadClient()', LAB_ROOTS + 'func downloadClient()')
    client = client.replace('MinVersion: tls.VersionTLS12}', 'MinVersion: tls.VersionTLS12, RootCAs: geoLabRoots()}')
    replacements = {}
    for original, content in ((catalog, urls), (store, client)):
        target = root / original.name
        target.write_text(content)
        replacements[str(original)] = str(target)
    manifest = root / 'lab-overlay.json'
    manifest.write_text(json.dumps({'Replace': replacements}))
    return manifest


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--destination', required=True, type=Path)
    print(overlay(stage_sources(parser.parse_args().destination)))
