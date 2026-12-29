#!/usr/bin/env python3
"""Package Android Go notices from the same commit and module cache as the APK."""
import argparse
import base64
import hashlib
import json
import os
from pathlib import Path
import re
import runpy
import subprocess
import sys
import tempfile
import zipfile


ROOT = Path(__file__).resolve().parents[1]
MOBILE = ROOT / 'mobile'
JNI = ROOT / 'app/android/app/src/main/jniLibs'
XRAY = 'github.com/xtls/xray-core@v1.260327.1-0.20261031132019-a4a3dff5b20c'
ENGINE = runpy.run_path(str(ROOT / 'scripts/android-engine-mod.py'))
WG = ENGINE['WG']
WIREGUARD = f"{WG['MODULE']}@{WG['VERSION']}"
SOURCES = (
    'LICENSE', 'mobile', 'daemon/go.mod', 'daemon/go.sum', 'daemon/profile', 'daemon/geodata',
    'daemon/wireguardprofile', 'daemon/routediag',
    'scripts/android-engine-mod.py', 'scripts/android-singbox', 'scripts/android-xray', 'scripts/build-android-core.sh',
    'scripts/package-android-notices.py', 'scripts/wireguard_compat.py',
    'scripts/dns_transport_compat.py', 'docs/android-licenses.md',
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


def engine_modules(mod, folder, sums):
    replacements = {(r['Old']['Path'], r['Old'].get('Version')): r['New']
                    for r in mod.get('Replace') or []}
    expected = {}
    sources = []
    for req in mod['Require']:
        path, version = req['Path'], req['Version']
        replacement = replacements.get((path, version), replacements.get((path, None)))
        dep = {'Path': path, 'Version': version}
        expected[path] = dep
        if path == 'velum/daemon':
            if replacement != {'Path': '../daemon'}:
                raise ValueError('Expected the tracked daemon sources')
            dep['Replace'] = {'Path': '../daemon', 'Version': '(devel)'}
            continue
        patched = None
        if replacement and 'Version' not in replacement:
            patched = Path(replacement['Path']).resolve()
            if patched.parent != folder:
                raise ValueError(f'Unexpected replacement for {path}')
            dep['Replace'] = {'Path': f"{ENGINE['BUILD_DIR']}/{patched.name}", 'Version': '(devel)'}
        elif replacement:
            path, version = replacement['Path'], replacement['Version']
            dep['Replace'] = {**replacement, 'Sum': sums[path, version]}
        else:
            dep['Sum'] = sums[path, version]
        sources.append((path, version, sums[path, version], patched))
    return expected, sources


def verify_engine(info, abi, arch, revision, version, expected):
    settings = {item['Key']: item['Value'] for item in info['Settings']}
    required = {'GOOS': 'android', 'GOARCH': arch, '-buildmode': 'c-shared',
                'vcs.revision': revision, '-trimpath': 'true'}
    if (info['Path'] != 'velum/mobile' or info['GoVersion'] != version
            or not required.items() <= settings.items()):
        raise ValueError(f'Unexpected Android build or revision for {abi}')
    seen = set()
    for dep in info['Deps']:
        path = dep['Path']
        if path in seen or dep != expected.get(path):
            raise ValueError(f'Unexpected {abi} dependency or replacement for {path}')
        seen.add(path)
    if missing := expected.keys() - seen:
        raise ValueError(f'Missing {abi} dependencies: ' + ', '.join(sorted(missing)))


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
    expected, modules = engine_modules(mod, folder, sums)
    revision = subprocess.check_output(['git', 'rev-parse', 'HEAD'], cwd=ROOT, text=True).strip()
    for abi, arch in (('arm64-v8a', 'arm64'), ('x86_64', 'amd64')):
        info = go('version', '-m', '-json', JNI / abi / 'libvelum.so')
        verify_engine(info, abi, arch, revision, tooling['GOVERSION'], expected)
    sources = [module_files(files, cache, *module) for module in modules]
    required = {
        'licenses/github.com/quic-go/qpack@v0.5.1/LICENSE.md',
        'licenses/github.com/quic-go/qpack@v0.6.0/LICENSE.md',
        f'licenses/{XRAY}/LICENSE',
        f'modified/{XRAY}/transport/internet/splithttp/velum_session.go',
        'scripts/android-xray/session.go',
        f'licenses/{WIREGUARD}/LICENSE',
        f"modified/{WIREGUARD}/{WG['SOURCE']}",
        'scripts/wireguard_compat.py',
        'scripts/dns_transport_compat.py',
        'modified/github.com/sagernet/sing-box@v1.12.12/dns/transport/udp.go',
        'modified/github.com/sagernet/sing-box@v1.12.12/common/dialer/default.go',
        'modified/github.com/sagernet/sing-box@v1.12.12/transport/v2rayhttp/conn.go',
        'modified/github.com/sagernet/sing-box@v1.12.12/transport/v2raygrpclite/conn.go',
        'modified/github.com/sagernet/sing-box@v1.12.12/transport/v2rayhttp/client.go',
        'modified/github.com/sagernet/sing-box@v1.12.12/transport/v2raygrpclite/client.go',
        'modified/github.com/sagernet/sing-box@v1.12.12/transport/v2rayhttp/velum_pool.go',
        'scripts/android-singbox/pool.go',
        'modified/github.com/sagernet/sing-box@v1.12.12/transport/wireguard/endpoint.go',
        'daemon/wireguardprofile/profile.go',
        'daemon/wireguardprofile/desktop.go',
    }
    if not required.issubset(files):
        raise ValueError('Missing Android engine licenses or sources: '
                         + ', '.join(sorted(required.difference(files))))
    notice = f"""Velum Android — GPL-3.0-or-later. See LICENSE.
https://github.com/ALEZOEX/Velum/tree/{revision}
Go runtime {tooling['GOVERSION']}. See licenses/go/LICENSE.

The Android library embeds sing-box v1.12.12, SagerNet wireguard-go
{WG['VERSION']} and Xray-core v26.10.31.
Velum modifies wireguard-go's {WG['SOURCE']} to resize a pooled UDP
address before copying the new IP when switching address families.
Velum modifies sing-box's dns/transport/udp.go so cancelling one DNS query
keeps other queries on the shared UDP socket alive. Network reset and
shutdown close the socket.
Velum modifies sing-box's common/dialer/default.go so cancelling a proxy
check interrupts a pending SOCKS, HTTP CONNECT or WebSocket upgrade handshake.
Velum synchronizes stream setup and cancellation in transport/v2rayhttp/conn.go
and transport/v2raygrpclite/conn.go without closing the pooled HTTP/2 socket.
Velum modifies transport/v2raygrpclite/client.go and transport/v2rayhttp/client.go
and adds transport/v2rayhttp/velum_pool.go from scripts/android-singbox/pool.go.
Ending a proxy check session closes gRPC-lite and HTTP/2 over TLS connections
even if they have yet to enter the pool. Cancelling one request keeps the
shared socket open for other requests.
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
