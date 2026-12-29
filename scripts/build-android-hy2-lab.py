#!/usr/bin/env python3
"""Stage a separate, disposable Android tree and build its lab-only JNI libraries."""
import argparse
import io
import json
import os
from pathlib import Path
import shutil
import subprocess
import tarfile


ROOT = Path(__file__).resolve().parents[1]
# This overlay is never part of a normal mobile build. The Android service sets
# engine.directory to noBackupFilesDir before calling prepare under its mutex.
LAB_TRUST = r'''
	if out["type"] == "hysteria2" {
		tls, ok := out["tls"].(map[string]any)
		if !ok || server != "10.0.2.2" || address != server || out["server_port"] != 19443 ||
			tls["enabled"] != true || tls["server_name"] != "localhost" || engine.directory == "" {
			return "", errors.New("unexpected lab Hysteria2 endpoint")
		}
		certFile := filepath.Join(engine.directory, "velum-hy2-lab-ca.pem")
		info, err := os.Lstat(certFile)
		if err != nil || !info.Mode().IsRegular() || info.Size() > 8192 {
			return "", errors.New("missing lab CA")
		}
		data, err := os.ReadFile(certFile)
		block, rest := pem.Decode(data)
		if err != nil || block == nil || block.Type != "CERTIFICATE" || len(rest) != 0 {
			return "", errors.New("invalid lab certificate")
		}
		ca, err := x509.ParseCertificate(block.Bytes)
		if err != nil || !ca.IsCA || ca.CheckSignatureFrom(ca) != nil {
			return "", errors.New("invalid lab CA")
		}
		tls["certificate"] = []string{string(pem.EncodeToMemory(block))}
	}
'''


def stage_sources(destination):
    root = destination.absolute()
    if root.parent.resolve(strict=True) != root.parent or any(c.isspace() for c in str(root)):
        raise ValueError('Use a path without symlinks, .. or whitespace')
    if any((folder / '.git').exists() for folder in root.parents):
        raise ValueError('Use a new private directory outside the repository')
    # Never copy ignored signing keys, application data, existing JNI libraries
    # or uncommitted changes from the working directory.
    archive = subprocess.check_output([
        'git', 'archive', '--format=tar', 'HEAD', '--', 'app', 'mobile', 'daemon',
        'scripts/build-android-core.sh', 'scripts/android-engine-mod.py',
        'scripts/android-xray', 'scripts/android-singbox',
        'scripts/wireguard_compat.py', 'scripts/dns_transport_compat.py',
    ], cwd=ROOT)
    root.mkdir(mode=0o700)
    with tarfile.open(fileobj=io.BytesIO(archive)) as source:
        for entry in source:
            name = Path(entry.name)
            if name.is_absolute() or '..' in name.parts or not (entry.isdir() or entry.isfile()):
                raise ValueError('Unexpected path or link in source archive')
            target = root / name
            if entry.isdir():
                target.mkdir(mode=0o700, exist_ok=True)
            else:
                with source.extractfile(entry) as src, target.open('xb') as dst:
                    shutil.copyfileobj(src, dst)

    return root


def stage(destination):
    root = stage_sources(destination)
    config = root / 'mobile/config.go'
    code = config.read_text()
    imports = 'import (\n'
    anchor = '\tout["server"] = ip.Unmap().String()\n'
    if code.count(imports) != 1 or code.count(anchor) != 1:
        raise ValueError('Review the lab overlay after mobile configuration changes')
    code = code.replace(imports, imports + '\t"crypto/x509"\n\t"encoding/pem"\n\t"os"\n\t"path/filepath"\n')
    replacement = root / 'lab-config.go'
    replacement.write_text(code.replace(anchor, LAB_TRUST + anchor))
    overlay = root / 'lab-overlay.json'
    overlay.write_text(json.dumps({'Replace': {str(config): str(replacement)}}))
    return overlay


def main():
    parser = argparse.ArgumentParser(description=__doc__, allow_abbrev=False)
    parser.add_argument('--destination', required=True, type=Path, help='new isolated build directory')
    args = parser.parse_args()
    overlay = stage(args.destination)
    env = dict(os.environ, GOFLAGS=f'-overlay={overlay}', GOPROXY='off', GOWORK='off')
    subprocess.run(['bash', 'scripts/build-android-core.sh'], cwd=overlay.parent, env=env, check=True)
    print(f'Lab JNI only. Build the disposable debug APK in {overlay.parent / "app"}')


if __name__ == '__main__':
    main()
