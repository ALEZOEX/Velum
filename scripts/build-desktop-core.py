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
DNS = runpy.run_path(str(ROOT / 'scripts/dns_transport_compat.py'))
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


def apply_udp_patch(module, patch):
    if os.name == 'nt':
        # Use Git for Windows to apply the verified module patches. Its
        # checkout can have CRLF, whereas module archive members use LF.
        subprocess.run(['git', '-c', 'core.autocrlf=false', 'apply', '--unidiff-zero', '-p1', '-'],
                       input=patch.read_bytes().replace(b'\r\n', b'\n'), cwd=module, check=True,
                       env=dict(ENV, GIT_CEILING_DIRECTORIES=str(module.parent)))
    else:
        subprocess.run(['patch', '--batch', '--fuzz=0', '-p1', '-i', str(patch)], cwd=module, check=True)


def patch_udp_cache(module):
    hashes = {
        'conn.go': 'e9bf3cce46822af56efcc86581920e8569fc7fbc71910ec9a72a5ac0a436ffbc',
        'service.go': '3011460ce5fb88b9b43722527098cd32752244089d04f13537a3bcb0db7623d0',
    }
    for name, digest in hashes.items():
        path = module / 'common/udpnat2' / name
        if hashlib.sha256(path.read_bytes()).hexdigest() != digest:
            raise SystemExit(f'Review UDP lease against pinned {name}')
    patch = ROOT / 'patches/sing-0.7.13-udp-lease.patch'
    apply_udp_patch(module, patch)


SING = dict(MODULE='github.com/sagernet/sing', VERSION='v0.7.13',
            CHECKSUM='h1:XNYgd8e3cxMULs/LLJspdn/deHrnPWyrrglNHeCUAYM=', patch_udp_cache=patch_udp_cache)


def linux_adapters(box):
    # The complete module was checked before applying these zero-context hunks.
    for name in ('tun-fd', 'linux-process', 'udp-lease', 'linux-prematch', 'wireguard-tcp'):
        patch = ROOT / 'patches' / f'sing-box-1.12.12-{name}.patch'
        subprocess.run(['patch', '--batch', '--fuzz=0', '-p1', '-i', str(patch)], cwd=box, check=True)
    shutil.copyfile(ROOT / 'patches/udp_lease_linux.go', box / 'common/process/udp_lease_linux.go')
    shutil.copyfile(ROOT / 'patches/socket_owner_linux.go', box / 'common/process/socket_owner_linux.go')
    # Share the wire format with velumd; the privileged core contains no
    # code for opening a lookup listener or changing credentials.
    client = box / 'common/process/processowner'
    client.mkdir()
    for source in ('wire_linux.go', 'client_linux.go'):
        shutil.copyfile(ROOT / 'daemon/processowner' / source, client / source)
    subprocess.run(['gofmt', '-w', 'option/tun.go', 'protocol/tun/inbound.go',
                    'common/process/searcher_linux.go', 'common/process/searcher_linux_shared.go',
                    'transport/wireguard/device_stack_gonet.go'],
                   cwd=box, check=True)


def windows_owner_adapter(box, *, tests=False):
    """Replace the source-only lookup in a disposable, verified Windows copy."""
    process = box / 'common/process'
    searcher = process / 'searcher_windows.go'
    data = searcher.read_bytes()
    if hashlib.sha256(data).hexdigest() != 'bcb9444ffb2b8c7e6d385ed13c34512cac05e3b46320e68105fc400db75232cb':
        raise SystemExit('Review Windows process lookup against the pinned sing-box source')
    # The pinned file ends with FindProcessInfo and getProcessPath. The adapter
    # keeps the process handle open while rechecking ownership instead.
    prefix = data[:data.index(b'\tpid, err := winiphlpapi.FindPid(network, source)')]
    prefix = prefix.replace(b'\t"syscall"\n', b'').replace(b'\n\t"golang.org/x/sys/windows"\n', b'')
    searcher.write_bytes(prefix + b'\treturn findSocketProcess(ctx, network, source, destination)\n}\n')
    for name in ('owner', 'match', 'table'):
        filename = f'socket_{name}_windows.go'
        shutil.copyfile(ROOT / 'patches' / filename, process / filename)
    if tests:
        for name in ('tcp', 'udp', 'table'):
            filename = f'socket_{name}_windows_test.go'
            shutil.copyfile(ROOT / 'patches' / filename, process / filename)


def windows_udp_adapter(box, env, replacement):
    """Share the cache with Linux, never its /proc lookup or TUN FD adapter."""
    apply_udp_patch(box, ROOT / 'patches/sing-box-1.12.12-udp-lease.patch')
    patched_module(box, env, SING, replacement, 'patch_udp_cache')
    for name in ('udp_lease_windows.go', 'udp_lease_windows_test.go'):
        shutil.copyfile(ROOT / 'patches' / name, box / 'common/process' / name)


def patched_module(box, env, source, name, apply):
    # Keep a version-specific, relative replacement in Go build info, without
    # leaking temporary paths. A different selected version must fail the build.
    module, version = source['MODULE'], source['VERSION']
    copy = verified_copy(box, name, module, version, source['CHECKSUM'])
    source[apply](copy)
    subprocess.run(['go', 'mod', 'edit', f'-replace={module}@{version}=./{name}'],
                   cwd=box, check=True, env=env)
    selected = json.loads(subprocess.check_output(
        ['go', 'list', '-mod=readonly', '-m', '-json', module], cwd=box, env=env))
    if selected['Version'] != version or selected.get('Replace', {}).get('Path') != './' + name:
        raise SystemExit(f'Pinned {module} replacement not selected')
    return copy


def main():
    parser = argparse.ArgumentParser(description=__doc__, allow_abbrev=False)
    parser.add_argument('--target', choices=['linux', 'windows'], required=True)
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument('--windows-process-owner-v2', action='store_true',
                      help='Opt in to the Windows process owner v2 release candidate')
    mode.add_argument('--windows-owner-lab', action='store_true',
                      help='Build the isolated Windows socket owner fixture')
    mode.add_argument('--wfp-lab', action='store_true',
                      help='Build the isolated Windows gVisor fixture without automatic firewall changes')
    parser.add_argument('--windows-udp-lease', action='store_true',
                        help='Recheck UDP ownership per packet in the Windows owner lab only')
    action = parser.add_mutually_exclusive_group()
    action.add_argument('--output', type=Path)
    action.add_argument('--test', action='store_true', help='Run socket owner, WireGuard and UDP DNS regressions')
    args = parser.parse_args()
    windows = args.target == 'windows'
    if args.windows_process_owner_v2 and not windows:
        parser.error('--windows-process-owner-v2 requires --target windows')
    if args.windows_udp_lease and not args.windows_owner_lab:
        parser.error('--windows-udp-lease requires --windows-owner-lab')
    if args.wfp_lab and (not windows or not args.output or args.output.name != 'sing-box-wfp-lab.exe'):
        parser.error('--wfp-lab requires --target windows and an explicit sing-box-wfp-lab.exe output')
    if args.windows_owner_lab and (not windows or not args.output or args.output.name != 'sing-box-owner-lab.exe'):
        parser.error('--windows-owner-lab requires --target windows and an explicit sing-box-owner-lab.exe output')
    output = (args.output or ROOT / 'bin' / ('sing-box.exe' if windows else 'sing-box')).absolute()
    tags = TAGS
    if args.windows_process_owner_v2:
        tags += ',velum_process_owner_v2'
    elif args.windows_owner_lab:
        tags += ',velum_owner_lab'
        if args.windows_udp_lease:
            tags += ',velum_udp_lab'
    env = dict(ENV, GOOS=args.target)
    with tempfile.TemporaryDirectory(prefix='velum-core-') as tmp:
        box = verified_copy(Path(tmp), 'sing-box', BOX, VERSION, CHECKSUM)
        DNS['patch_dns_transport'](box)
        if not windows:
            linux_adapters(box)
            sing = patched_module(box, env, SING, 'velum-sing-udp2-owner1', 'patch_udp_cache')
        wg = patched_module(box, env, WG, 'velum-wireguard-go', 'patch_wireguard')
        if args.windows_owner_lab:
            windows_owner_adapter(box)
            if args.windows_udp_lease:
                windows_udp_adapter(box, env, 'velum-win-udp2')
        if args.windows_process_owner_v2:
            windows_owner_adapter(box, tests=True)
            windows_udp_adapter(box, env, 'velum-win-owner2')
        if args.wfp_lab or args.windows_owner_lab:
            tun = runpy.run_path(str(ROOT / 'scripts/windows_tun_compat.py'))
            patched_module(box, env, tun, 'velum-wfp-lab-tun', 'patch_windows_tun')
        if args.test:
            if not windows:
                shutil.copyfile(ROOT / 'scripts/testdata/wireguard_stack_tcp_test.go',
                                box / 'transport/wireguard/velum_tcp_test.go')
                subprocess.run(['go', 'test', '-mod=readonly', '-count=1', '-timeout=30s',
                                '-parallel=8', '-tags', tags, '-run', '^TestVelumWireGuardTCP',
                                './transport/wireguard'], cwd=box, env=env, check=True)
                shutil.copyfile(ROOT / 'scripts/testdata/socket_owner_linux_test.go',
                                box / 'common/process/socket_owner_linux_test.go')
                shutil.copyfile(ROOT / 'patches/udp_lease_linux_test.go',
                                box / 'common/process/udp_lease_linux_test.go')
                shutil.copyfile(ROOT / 'patches/udp_cache_linux_test.go',
                                sing / 'common/udpnat2/udp_cache_linux_test.go')
                shutil.copyfile(ROOT / 'patches/prematch_linux_test.go',
                                box / 'route/prematch_linux_test.go')
                subprocess.run(['go', 'test', '-mod=readonly', '-count=1', '-timeout=1m', '-run',
                                '^TestVelum(SocketOwner|UDP|PreMatch)', './common/process', './route',
                                SING['MODULE'] + '/common/udpnat2'],
                               cwd=box, env=env, check=True)
            shutil.copyfile(ROOT / 'scripts/testdata/wireguard_addr_test.go',
                            wg / 'conn/velum_addr_test.go')
            subprocess.run(['go', 'test', '-mod=readonly', '-count=1', '-run',
                            '^TestVelumPooledDestination$', WG['MODULE'] + '/conn'],
                           cwd=box, env=env, check=True)
            # Run the same public transport contracts with desktop dependencies.
            udp_tests = [ROOT / 'mobile' / name for name in (
                'dns_cancel_test.go', 'dns_transport_close_test.go', 'dns_transport_reset_test.go',
                'dns_transport_edns_test.go', 'dns_transport_dial_test.go',
            )]
            subprocess.run(['go', 'test', '-mod=readonly', '-count=1', '-timeout=2m', *udp_tests],
                           cwd=box, env=env, check=True)
            # Keep the default regressions independent of the owner adapter.
            if windows and not args.windows_process_owner_v2:
                windows_owner_adapter(box, tests=True)
        if windows and (args.test or (args.windows_process_owner_v2 and os.name == 'nt')):
            test_tags = ['-tags', tags] if args.windows_process_owner_v2 else []
            subprocess.run(['go', 'test', '-mod=readonly', '-count=1', *test_tags, '-run',
                            '^TestVelumWindowsOwner', './common/process'], cwd=box, env=env, check=True)
        if args.test:
            return
        output.parent.mkdir(parents=True, exist_ok=True)
        ldflags = ('-s -w ' if windows else '') + f'-X {BOX}/constant.Version={VERSION[1:]}'
        # A module archive has no checkout. Do not stamp a repository
        # enclosing TMPDIR into a third-party binary.
        if args.windows_udp_lease and os.name == 'nt':
            subprocess.run(['go', 'test', '-mod=readonly', '-count=1', '-run',
                            '^TestVelumWindowsOwnerUDP', './common/process'],
                           cwd=box, env=env, check=True)
        subprocess.run(['go', 'build', '-mod=readonly', '-buildvcs=false', '-trimpath', '-ldflags', ldflags,
                        '-tags', tags, '-o', str(output), './cmd/sing-box'],
                       cwd=box, env=env, check=True)
    print(f'Built {args.target} sing-box {VERSION} with WireGuard and UDP DNS fixes: {output}')


if __name__ == '__main__':
    main()
