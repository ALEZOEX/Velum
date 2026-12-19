#!/usr/bin/env python3
"""Package Android Go notices from the same commit and module cache as the APK."""
import argparse
import base64
import hashlib
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile
import zipfile


ROOT = Path(__file__).resolve().parents[1]
MOBILE = ROOT / 'mobile'
SOURCES = (
    'LICENSE', 'mobile', 'daemon/go.mod', 'daemon/go.sum', 'daemon/profile', 'daemon/geodata',
    'daemon/wireguardprofile',
    'scripts/android-engine-mod.py', 'scripts/android-xray', 'scripts/build-android-core.sh',
    'scripts/package-android-notices.py', 'docs/android-licenses.md',
    'app/android/app/src/main/assets/licenses/zxing-core',
    'app/assets/fonts/LICENSE', 'app/assets/icons/LICENSE',
)
NOTICES = re.compile(r'^(license|licence|copying|notice|copyright|authors|patents)([.-]|$)', re.I)


def project_files():
    # Keep untracked profiles, build products and local configuration out.
    subprocess.run(['git', 'diff', '--quiet', 'HEAD', '--', *SOURCES], cwd=ROOT, check=True)
    names = subprocess.check_output(['git', 'ls-files', '-z', '--', *SOURCES], cwd=ROOT, text=True)
    files = {}
    for name in names.strip('\0').split('\0'):
        path = ROOT / name
        if path.resolve() != path or not path.is_file():
            raise ValueError(f'Unexpected source path {name}')
        files[name] = path.read_bytes()
    return files


def module_files(files, cache, module, version, checksum, patched):
    # Recompute Go h1 over the original ZIP, including nested license files.
    prefix = f'{module}@{version}/'
    escaped = re.sub('[A-Z]', lambda m: '!' + m[0].lower(), f'{module}/@v/{version}.zip')
    digest = hashlib.sha256()
    changed = {}
    with zipfile.ZipFile(cache / escaped) as archive:
        names = set(archive.namelist())
        for name in sorted(names):
            if not name.startswith(prefix) or '..' in name.split('/') or '\\' in name:
                raise ValueError(f'Unexpected module path {name}')
            data = archive.read(name)
            digest.update(f'{hashlib.sha256(data).hexdigest()}  {name}\n'.encode())
            if NOTICES.match(Path(name).name) and data:
                files['licenses/' + name] = data
            if patched and name.endswith('.go'):
                local = patched / name[len(prefix):]
                updated = local.read_bytes()
                if updated != data:
                    changed[name] = updated
        if patched:
            for local in patched.rglob('*.go'):
                name = prefix + local.relative_to(patched).as_posix()
                if name not in names:
                    changed[name] = local.read_bytes()
    if 'h1:' + base64.b64encode(digest.digest()).decode() != checksum:
        raise ValueError(f'Unexpected Go module checksum for {prefix}')
    if not any(key.startswith('licenses/' + prefix + 'LICENSE') for key in files):
        raise ValueError(f'Missing license for {prefix}')
    if patched and not changed:
        raise ValueError(f'Expected modified Go files for {prefix}')
    for name, data in changed.items():
        files['modified/' + name] = data
    return f'{module} {version} {checksum}\nhttps://proxy.golang.org/{escaped}\n'


def collect(files, folder):
    env = dict(os.environ, GOWORK='off', GOPROXY='off')

    def go(*args):
        return json.loads(subprocess.check_output(['go', *args], cwd=MOBILE, env=env))

    tooling = go('env', '-json', 'GOVERSION', 'GOROOT', 'GOMODCACHE')
    license_path = Path(tooling['GOROOT']) / 'LICENSE'
    if not license_path.is_file():
        license_path = Path('/usr/share/licenses/go/LICENSE')
    files['licenses/go/LICENSE'] = license_path.read_bytes()
    if not files['licenses/go/LICENSE']:
        raise ValueError('Empty Go license')
    cache = Path(tooling['GOMODCACHE']) / 'cache/download'
    sums = {}
    for line in files['mobile/xray.sum'].decode().splitlines():
        module, version, checksum = line.split()
        sums[module, version] = checksum

    # Reuse the build's checks and transformations in an isolated directory.
    subprocess.run([sys.executable, '-I', ROOT / 'scripts/android-engine-mod.py', folder],
                   cwd=MOBILE, check=True, env=env)
    mod = go('mod', 'edit', '-json', f'-modfile={folder}/mobile.mod')
    replacements = {r['Old']['Path']: r['New'] for r in mod['Replace']}
    if 'github.com/xtls/xray-core' in replacements and 'scripts/android-xray/session.go' not in files:
        raise ValueError('Missing tracked Android Xray source scripts/android-xray/session.go')
    sources = []
    for req in mod['Require']:
        if req['Path'] == 'velum/daemon':
            continue  # Local packages are tracked by project_files().
        dep = replacements.get(req['Path'], req)
        patched = None
        if 'Version' not in dep:
            patched = Path(dep['Path']).resolve()
            if patched.parent != folder:
                raise ValueError(f'Unexpected replacement for {req["Path"]}')
            dep = req
        module, version = dep['Path'], dep['Version']
        sources.append(module_files(files, cache, module, version, sums[module, version], patched))
    required = {
        'licenses/github.com/sagernet/wireguard-go@v0.0.1-beta.7/LICENSE',
        'modified/github.com/sagernet/sing-box@v1.12.12/transport/wireguard/endpoint.go',
        'daemon/wireguardprofile/profile.go',
        'daemon/wireguardprofile/desktop.go',
    }
    if not required.issubset(files):
        raise ValueError('Missing WireGuard license or Android engine sources: '
                         + ', '.join(sorted(required.difference(files))))
    revision = subprocess.check_output(['git', 'rev-parse', 'HEAD'], cwd=ROOT, text=True).strip()
    notice = f"""Velum Android — GPL-3.0-or-later. See LICENSE.
https://github.com/ALEZOEX/Velum/tree/{revision}
Go runtime {tooling['GOVERSION']}. See licenses/go/LICENSE.

The Android library embeds sing-box v1.12.12, SagerNet wireguard-go
v0.0.1-beta.7 and Xray-core v26.10.31.
Velum is independent of SagerNet and XTLS. See the sing-box LICENSE for
the additional condition on names and association. Xray-core uses MPL 2.0.
See docs/android-licenses.md for the pinned upstream links and local changes.
Original module notices are under licenses/. Modified Go files are under
modified/. The build scripts and mobile sources accompany this notice.
Flutter notices are in assets/flutter_assets/NOTICES.Z inside the APK.

Go module sources and h1 checksums from mobile/xray.mod and mobile/xray.sum

"""
    files['NOTICE'] = (notice + '\n'.join(sorted(sources))).encode()


def package(output):
    if output.suffix != '.zip':
        raise ValueError('Expected a .zip output file')
    files = project_files()
    with tempfile.TemporaryDirectory() as tmp:
        collect(files, Path(tmp).resolve())
    files['SHA256SUMS'] = ''.join(
        f'{hashlib.sha256(files[name]).hexdigest()}  {name}\n' for name in sorted(files)
    ).encode()
    output.parent.mkdir(parents=True, exist_ok=True)
    with zipfile.ZipFile(output, 'w') as archive:
        for name in sorted(files):
            archive.writestr(zipfile.ZipInfo(name), files[name], compress_type=zipfile.ZIP_DEFLATED)
    with zipfile.ZipFile(output) as archive:
        if archive.namelist() != sorted(files) or any(archive.read(k) != v for k, v in files.items()):
            raise ValueError('Android notices archive failed verification')
    print(f'{output} verified, {len(files)} files')


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('output', type=Path)
    try:
        package(parser.parse_args().output)
    except (OSError, ValueError, KeyError, subprocess.CalledProcessError, zipfile.BadZipFile) as error:
        parser.exit(1, f'Cannot package Android notices: {error}\n')
