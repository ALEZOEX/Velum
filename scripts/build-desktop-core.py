#!/usr/bin/env python3
"""Build a pinned desktop core without writing to shared module sources."""
import argparse
import base64
import hashlib
import json
import os
from pathlib import Path
import runpy
import shutil
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]
WG = runpy.run_path(str(ROOT / 'scripts/wireguard_compat.py'))
BOX = 'github.com/sagernet/sing-box'
VERSION = 'v1.12.12'
CHECKSUM = 'h1:brSb4zdL5CfqXB0ss1jrT+srPUbKanyWhbswkte/z5Y='
TAGS = 'with_utls,with_quic,with_clash_api,with_gvisor,with_wireguard'
ENV = dict(os.environ, GOWORK='off')


def verified_copy(parent, name, module, version, checksum):
    """Check both Go's metadata and the bytes we actually build."""
    target = parent / name
    pin = f'{module}@{version}'
    meta = json.loads(subprocess.check_output(
        ['go', 'mod', 'download', '-json', pin], cwd=parent, env=ENV))
    if (meta.get('Path'), meta.get('Version'), meta.get('Sum')) != (module, version, checksum):
        raise SystemExit(f'Expected the verified module {pin}')
    # Never carry a symlink out of the original tree during the copy.
    shutil.copytree(meta['Dir'], target, symlinks=True, copy_function=shutil.copyfile)
    target.chmod(0o700)
    files = []
    for path in target.rglob('*'):
        if path.is_symlink():
            raise SystemExit(f'Unexpected symlink in {pin}')
        if path.is_dir():
            path.chmod(0o700)
        elif path.is_file():
            files.append(path.relative_to(target).as_posix())
        else:
            raise SystemExit(f'Unexpected source object in {pin}')
    digest = hashlib.sha256()
    for path in sorted(files):
        h = hashlib.sha256((target / path).read_bytes()).hexdigest()
        digest.update(f'{h}  {pin}/{path}\n'.encode())
    if 'h1:' + base64.b64encode(digest.digest()).decode() != checksum:
        raise SystemExit(f'Unexpected contents in {pin}')
    return target


def linux_fd_adapter(box):
    # The complete module was checked before applying these zero-context hunks.
    patch = ROOT / 'patches/sing-box-1.12.12-tun-fd.patch'
    subprocess.run(['patch', '--batch', '--fuzz=0', '-p1', '-i', str(patch)], cwd=box, check=True)
    subprocess.run(['gofmt', '-w', 'option/tun.go', 'protocol/tun/inbound.go'], cwd=box, check=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--target', choices=['linux', 'windows'], required=True)
    action = parser.add_mutually_exclusive_group()
    action.add_argument('--output', type=Path)
    action.add_argument('--test', action='store_true', help='Only run the native address reuse regression')
    args = parser.parse_args()
    windows = args.target == 'windows'
    output = (args.output or ROOT / 'bin' / ('sing-box.exe' if windows else 'sing-box')).absolute()
    env = dict(ENV, GOOS=args.target)
    with tempfile.TemporaryDirectory(prefix='velum-core-') as tmp:
        box = verified_copy(Path(tmp), 'sing-box', BOX, VERSION, CHECKSUM)
        if not windows:
            linux_fd_adapter(box)
        # Keep the relative replacement in Go build info, without temporary
        # paths. A different selected version must not silently skip the fix.
        module, version = WG['MODULE'], WG['VERSION']
        wg = verified_copy(box, 'velum-wireguard-go', module, version, WG['CHECKSUM'])
        WG['patch_wireguard'](wg)
        subprocess.run(['go', 'mod', 'edit', f'-replace={module}@{version}=./{wg.name}'],
                       cwd=box, check=True, env=env)
        selected = json.loads(subprocess.check_output(
            ['go', 'list', '-mod=readonly', '-m', '-json', module], cwd=box, env=env))
        if selected['Version'] != version or selected.get('Replace', {}).get('Path') != './' + wg.name:
            raise SystemExit('Pinned WireGuard replacement not selected')
        if args.test:
            shutil.copyfile(ROOT / 'scripts/testdata/wireguard_addr_test.go',
                            wg / 'conn/velum_addr_test.go')
            subprocess.run(['go', 'test', '-mod=readonly', '-count=1', '-run',
                            '^TestVelumPooledDestination$', module + '/conn'],
                           cwd=box, env=env, check=True)
            return
        output.parent.mkdir(parents=True, exist_ok=True)
        ldflags = ('-s -w ' if windows else '') + f'-X {BOX}/constant.Version={VERSION[1:]}'
        # A module archive has no checkout. Do not stamp a repository
        # enclosing TMPDIR into a third-party binary.
        subprocess.run(['go', 'build', '-mod=readonly', '-buildvcs=false', '-trimpath', '-ldflags', ldflags,
                        '-tags', TAGS, '-o', str(output), './cmd/sing-box'],
                       cwd=box, env=env, check=True)
    print(f'Built {args.target} sing-box {VERSION} with WireGuard address fix: {output}')


if __name__ == '__main__':
    main()
