#!/usr/bin/env python3
"""Package a Flutter release with the matching Velum backend. Never runs the payload."""
import argparse
import hashlib
import mmap
from pathlib import Path, PureWindowsPath
import re
import runpy
import subprocess
import tarfile
import tempfile
import zipfile


ROOT = Path(__file__).resolve().parents[1]
WG = runpy.run_path(str(ROOT / 'scripts/wireguard_compat.py'))
BUNDLES = {
    'linux': ROOT / 'app/build/linux/x64/release/bundle',
    'windows': ROOT / 'app/build/windows/x64/runner/Release',
}
ARCHIVES = {'linux': 'velum-linux-x64.tar.gz', 'windows': 'velum-windows-x64.zip'}
GUI = {
    'linux': ('velum', 'lib/libapp.so', 'lib/libflutter_linux_gtk.so',
              'lib/libfile_selector_linux_plugin.so', 'lib/libcnativeapi.so'),
    'windows': ('velum.exe', 'data/app.so', 'flutter_windows.dll',
                'file_selector_windows_plugin.dll', 'cnativeapi.dll'),
}
BACKENDS = {
    'velumd': b'velum/daemon',
    'sing-box': b'github.com/sagernet/sing-box/cmd/sing-box',
    'xray': b'github.com/xtls/xray-core/main',
}
LINUX_SCRIPTS = (
    'scripts/init-client.py', 'scripts/install-linux-service.sh',
    'scripts/uninstall-linux-service.sh', 'scripts/linux_service_installer.py',
    'packaging/linux/velum-service-control',
)
SUPPORT = {
    'linux': (*LINUX_SCRIPTS, 'packaging/linux/app.velum.service.policy',
              'patches/sing-box-1.12.12-tun-fd.patch',
              'patches/sing-box-1.12.12-linux-process.patch',
              'patches/sing-box-1.12.12-linux-prematch.patch', 'patches/prematch_linux_test.go',
              'patches/sing-box-1.12.12-wireguard-tcp.patch',
              'scripts/testdata/wireguard_stack_tcp_test.go',
              'patches/socket_owner_linux.go', 'scripts/testdata/socket_owner_linux_test.go',
              'patches/sing-0.7.13-udp-lease.patch', 'patches/sing-box-1.12.12-udp-lease.patch',
              'patches/udp_lease_linux.go', 'patches/udp_lease_linux_test.go',
              'daemon/processowner/wire_linux.go', 'daemon/processowner/client_linux.go',
              'patches/udp_cache_linux_test.go',
              'scripts/build-linux-core.py', 'scripts/linux-guard/velum_guard.py'),
    'windows': ('scripts/install-windows-service.ps1',),
}
WINDOWS_OWNER_SOURCES = (
    'patches/sing-0.7.13-udp-lease.patch', 'patches/sing-box-1.12.12-udp-lease.patch',
    'patches/socket_owner_windows.go', 'patches/socket_match_windows.go',
    'patches/socket_table_windows.go', 'patches/udp_lease_windows.go',
    'patches/socket_tcp_windows_test.go', 'patches/socket_udp_windows_test.go',
    'patches/socket_table_windows_test.go', 'patches/udp_lease_windows_test.go',
)
EXECUTABLES = {'velum', 'bin/velumd', 'bin/sing-box', 'bin/xray', *LINUX_SCRIPTS}


def check_executable(path, target):
    """Catch the wrong OS or architecture before archiving a mixed build."""
    with path.open('rb') as binary:
        header = binary.read(64)
        if target == 'linux':
            if header.startswith(b'\x7fELF\x02\x01') and header[18:20] == b'\x3e\x00':
                return
        elif header.startswith(b'MZ') and len(header) == 64:
            binary.seek(int.from_bytes(header[60:64], 'little'))
            if binary.read(6) == b'PE\x00\x00\x64\x86':
                return
    raise ValueError(f'Expected {target} x64 executable: {path}')


def core_build_information(data, path):
    # Go's cmd/go/internal/modload/build.go frames the embedded module info
    # with these two sentinels. Both the runtime and the external reader may
    # get a copy. Compare whole records before checking tags within one copy.
    prefix = bytes.fromhex('3077af0c9274080241e1c107e6d618e6')
    suffix = bytes.fromhex('f932433186182072008242104116d8f2')
    record = None
    begin = data.find(prefix)
    while begin != -1:
        begin += len(prefix)
        end = data.find(suffix, begin)
        if end == -1 or data.find(prefix, begin, end) != -1:
            raise ValueError(f'Incomplete Go build information in {path}')
        if record is None:
            record = data[begin:end]
        elif record != data[begin:end]:
            raise ValueError(f'Conflicting Go build information in {path}')
        begin = data.find(prefix, end + len(suffix))
    if not record or not record.startswith(b'path\t' + BACKENDS['sing-box'] + b'\nmod\t'):
        raise ValueError(f'Missing Go build information in {path}')
    return record


def check_backend(path, target, name):
    # Detect mixed-up builds without requiring Go or launching a payload.
    check_executable(path, target)
    with path.open('rb') as binary, mmap.mmap(binary.fileno(), 0, access=mmap.ACCESS_READ) as data:
        if data.find(b'path\t' + BACKENDS[name] + b'\nmod\t') == -1:
            raise ValueError(f'Expected Go package {BACKENDS[name].decode()} in {path}')
        if name != 'sing-box':
            return ()
        if data.find(b'=>\t./velum-win-udp') != -1:
            raise ValueError(f'Cannot package a Windows UDP lab core: {path}')
        if data.find(b'=>\t./velum-wfp-lab-tun') != -1:
            raise ValueError(f'Cannot package a WFP lab core: {path}')
        info = core_build_information(data, path)
        tags = b'with_utls,with_quic,with_clash_api,with_gvisor,with_wireguard'
        tag_key = b'\nbuild\t-tags='
        owner_v2 = target == 'windows' and tag_key + tags + b',velum_process_owner_v2\n' in info
        if info.count(tag_key) != 1 or not (owner_v2 or tag_key + tags + b'\n' in info):
            raise ValueError(f'Expected sing-box build tags {tags.decode()} in {path}')
        replacement = (
            f"\ndep\t{WG['MODULE']}\t{WG['VERSION']}\n"
            '=>\t./velum-wireguard-go\t(devel)\t\n'
        )
        if replacement.encode() not in info:
            raise ValueError(f'Expected local wireguard-go replacement in {path}')
        has_fd = data.find(b'json:"file_descriptor,omitempty"') != -1
        if has_fd != (target == 'linux'):
            raise ValueError(f'Wrong TUN FD adapter for {target}: {path}')
        if (data.find(b'velum: ambiguous socket owner') != -1) != (target == 'linux'):
            raise ValueError(f'Wrong socket owner lookup for {target}: {path}')
        # A previous FD-capable Linux core has the same upstream version and
        # tags, but it can reuse an unrelated process's direct UDP session.
        local_sing = b'=>\t./velum-sing'
        sing_dep = b'\ndep\tgithub.com/sagernet/sing\t'
        pinned_sing = sing_dep + b'v0.7.13\n'
        guarded = pinned_sing + local_sing + b'-udp2-owner1\t(devel)\t\n'
        if (target == 'linux' and (guarded not in info or info.count(local_sing) != 1
                                  or info.count(sing_dep) != 1) or
                target == 'windows' and data.find(local_sing) != -1):
            raise ValueError(f'Wrong UDP session ownership adapter for {target}: {path}')
        # A release tag and the version-specific replacement must occur together.
        # Reject a second (even identical) record and near-miss replacement names.
        win_prefix = b'=>\t./velum-win-'
        if owner_v2:
            win_guard = pinned_sing + win_prefix + b'owner2\t(devel)\t\n'
            if win_guard not in info or info.count(win_prefix) != 1 or info.count(sing_dep) != 1:
                raise ValueError(f'Expected Windows process owner v2 replacement in {path}')
            return WINDOWS_OWNER_SOURCES
        if data.find(win_prefix) != -1:
            raise ValueError(f'Unexpected Windows process owner replacement in {path}')
        return ()


def check_windows_asset(relative, seen):
    # Include directories so a file cannot also name a parent after extraction.
    path = PureWindowsPath(relative)
    name = relative.name
    device = name.partition('.')[0].rstrip(' ').upper()
    if (path in seen or name.endswith((' ', '.')) or re.search(r'[\x00-\x1f<>:"/\\|?*]', name)
            or re.fullmatch(r'CON|PRN|AUX|NUL|CONIN\$|CONOUT\$|(?:COM|LPT)[1-9¹²³]', device)):
        raise ValueError(f'Unsafe or duplicate Windows asset path: {relative}')
    seen.add(path)


def files_for(target, bundle, binaries):
    suffix = '.exe' if target == 'windows' else ''
    files = {}

    def add(base, name, archive_name=None):
        path = base / name
        if path.is_symlink() or path.resolve() != base.resolve() / name:
            raise ValueError(f'Symbolic links are not allowed: {path}')
        if not path.is_file() or not path.stat().st_size:
            raise ValueError(f'Missing or empty input: {path}')
        files[archive_name or name] = path

    for name in GUI[target]:
        add(bundle, name)
        if name == GUI[target][0] or name.endswith('.dll'):
            check_executable(files[name], target)
    add(bundle, 'data/icudtl.dat')
    # Only the generated asset tree is recursive. Build directories can also
    # contain test manifests with absolute paths, old backends or local logs.
    assets = bundle / 'data/flutter_assets'
    windows_assets = set()
    for path in sorted(assets.rglob('*')):
        relative = path.relative_to(bundle)
        if target == 'windows':
            check_windows_asset(relative, windows_assets)
        if path.is_symlink() or not path.is_dir():
            if any(part.startswith('.') or '\\' in part for part in relative.parts):
                raise ValueError(f'Unexpected asset path: {relative}')
            add(bundle, relative.as_posix())
            if path.name != 'LICENSE' and path.suffix not in {
                    '.json', '.bin', '.Z', '.png', '.svg', '.ttf', '.otf', '.frag'}:
                raise ValueError(f'Unexpected Flutter asset: {relative}')
    for name in ('AssetManifest.bin', 'NativeAssetsManifest.json', 'FontManifest.json', 'NOTICES.Z',
                 'assets/icons/LICENSE', 'assets/fonts/LICENSE', 'assets/fonts/NotoSans-Regular.ttf',
                 'assets/tray/velum.png', 'assets/tray/tray_running.png', 'assets/tray/tray_error.png',
                 'assets/tray/tray_connecting.png', 'assets/tray/tray_disconnected.png'):
        if 'data/flutter_assets/' + name not in files:
            raise ValueError(f'Missing Flutter asset: {name}')

    for name in BACKENDS:
        filename = name + suffix
        add(binaries, filename, 'bin/' + filename)
        for source in check_backend(binaries / filename, target, name):
            add(ROOT, source)
    add(ROOT, 'patches/LICENSE.wireguard-go', 'bin/LICENSE.wireguard-go')
    add(binaries, 'LICENSE.xray' + suffix, 'bin/LICENSE.xray' + suffix)
    if (binaries / 'LICENSE.sing-box').exists():
        add(binaries, 'LICENSE.sing-box', 'bin/LICENSE.sing-box')
    else:
        cache = Path(subprocess.check_output(['go', 'env', 'GOMODCACHE'], text=True).strip())
        add(cache, 'github.com/sagernet/sing-box@v1.12.12/LICENSE', 'bin/LICENSE.sing-box')

    # Keep the documentation index usable offline without archiving a whole
    # developer directory (which may contain private working notes).
    for name in ('LICENSE', 'NOTICE', 'README.md', 'docs/packaging.md',
                 'docs/README.md', 'docs/product.md', 'docs/design.md',
                 'docs/subscription-import.md',
                 'docs/help/subscription-count-ru.md', 'docs/help/geo-quickstart-ru.md',
                 'docs/help/android-field-ru.md', 'docs/help/desktop-games-ru.md',
                 'docs/help/android-apps-ru.md',
                 'docs/help/arch-start-ru.md', 'docs/linux.md',
                 'docs/architecture.md', 'docs/adr/0001-runtime-ownership.md',
                 'docs/feature-matrix.md', 'docs/roadmap.md', 'docs/development.md',
                 'docs/testing.md', 'docs/releasing.md', 'docs/security.md',
                 'docs/windows-runtime.md', 'docs/windows-owner-lab.md',
                 'docs/android.md', 'docs/android-peer.md',
                 'docs/adr/0002-android-tun-detach.md', 'docs/integration.md',
                 'docs/adr/0003-android-xray.md', 'docs/android-licenses.md',
                 'docs/adr/0004-dns-policy.md', 'docs/adr/0005-route-policy.md',
                 'docs/adr/0006-linux-split-dns.md',
                 'docs/adr/0007-offline-geo.md', 'docs/adr/0008-android-updates.md',
                 'docs/adr/0009-subscription-policy.md', 'docs/adr/0010-linux-process-routing.md',
                 'docs/adr/0011-android-subscription-apps.md',
                 'docs/adr/0012-linux-resolver-filter.md', 'docs/adr/0013-linux-managed-guard.md',
                 'docs/examples/routing/README.md',
                 'docs/examples/routing/ru-direct.json',
                 'docs/examples/routing/games-proxy-ru-direct.json',
                 'docs/examples/routing/five-games-proxy-ru-direct.json',
                 'docs/geodata.md', 'docs/routing-exchange.md', 'docs/epic-games-windows.md',
                 'docs/geodata-review-2026-12-26.md', 'docs/geodata-review-2026-12-27.md',
                 'docs/geodata-ads-review.md',
                 'docs/windows-guard.md', 'docs/android-protection.md', 'docs/sip008.md',
                 'docs/linux-guard.md', 'docs/android-qr.md', 'docs/routing.md', 'docs/wireguard.md',
                 'docs/android-transports.md', 'docs/android-vpn-test.md', 'docs/android-xhttp.md',
                 'docs/android-device-verification.md',
                 'docs/verification.md', 'docs/alpha-status.md', 'docs/arena-flutter.md',
                 'docs/linux-direct-cidr.md', 'docs/linux-gui-vm.md', 'docs/dynamic-endpoint.md',
                 'docs/linux-tun-ownership.md', 'docs/linux-systemd-recovery.md',
                 'docs/window-lifecycle.md', 'docs/linux-service.md', 'docs/windows.md',
                 'docs/windows-service-acl.md', 'docs/windows-service-acl-review.md',
                 'scripts/fetch-xray.py', 'scripts/build-desktop-core.py', 'scripts/wireguard_compat.py',
                 'scripts/dns_transport_compat.py', 'scripts/testdata/wireguard_addr_test.go',
                 'mobile/dns_cancel_test.go', 'mobile/dns_transport_close_test.go',
                 'mobile/dns_transport_reset_test.go', 'mobile/dns_transport_edns_test.go',
                 'mobile/dns_transport_dial_test.go',
                 'patches/README.md', *SUPPORT[target]):
        add(ROOT, name)
    if target == 'windows':
        add(binaries, 'LICENSE.wintun', 'bin/LICENSE.wintun')
        add(ROOT, 'packaging/windows/README-WINDOWS.txt', 'README-WINDOWS.txt')
    else:
        # Match GtkApplication's Wayland app ID. Installers expose velum on PATH.
        add(ROOT, 'packaging/linux/org.velum.velum.desktop',
            'share/applications/org.velum.velum.desktop')
        add(bundle, 'data/flutter_assets/assets/tray/velum.png',
            'share/icons/hicolor/256x256/apps/org.velum.velum.png')
    return files


def digest(stream):
    checksum = hashlib.sha256()
    for block in iter(lambda: stream.read(1024 * 1024), b''):
        checksum.update(block)
    return checksum.hexdigest()


def verify_member(path, stream):
    with path.open('rb') as original, stream:
        if digest(original) != digest(stream):
            raise ValueError(f'Archive content differs from input: {path}')


def package_linux(output, files):
    # Explicit directory modes keep the installer usable under a group-writable umask.
    directories = {'bundle'}
    for name in files:
        directories.update(p.as_posix() for p in (Path('bundle') / name).parents if p != Path('.'))
    modes = {name: 0o755 if name in EXECUTABLES else 0o644 for name in files}
    with tarfile.open(output, 'w:gz', compresslevel=6) as archive:
        for directory in sorted(directories):
            entry = tarfile.TarInfo(directory)
            entry.type = tarfile.DIRTYPE
            entry.mode = 0o755
            archive.addfile(entry)
        for name, path in sorted(files.items()):
            entry = tarfile.TarInfo('bundle/' + name)
            entry.mode = modes[name]
            entry.size = path.stat().st_size
            with path.open('rb') as source:
                archive.addfile(entry, source)
    with tarfile.open(output, 'r:gz') as archive:
        expected = {'bundle/' + name: name for name in files}
        for entry in archive:
            if entry.isdir() and entry.mode == 0o755 and entry.name in directories:
                directories.remove(entry.name)
                continue
            name = expected.pop(entry.name, None)
            if not entry.isfile() or not name or modes[name] != entry.mode:
                raise ValueError(f'Unexpected tar member or mode: {entry.name}')
            verify_member(files[name], archive.extractfile(entry))
        if expected or directories:
            raise ValueError('Incomplete tar archive')


def package_windows(output, files):
    with zipfile.ZipFile(output, 'w', compression=zipfile.ZIP_DEFLATED) as archive:
        for name, path in sorted(files.items()):
            archive.write(path, name)
    with zipfile.ZipFile(output) as archive:
        if sorted(archive.namelist()) != sorted(files):
            raise ValueError('Unexpected ZIP contents')
        for name, path in files.items():
            verify_member(path, archive.open(name))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('target', choices=BUNDLES)
    parser.add_argument('--bundle', type=Path)
    parser.add_argument('--bin-dir', type=Path, default=ROOT / 'bin')
    parser.add_argument('--output-dir', type=Path, default=ROOT / 'dist')
    args = parser.parse_args()
    files = files_for(args.target, args.bundle or BUNDLES[args.target], args.bin_dir)
    destination = args.output_dir / ARCHIVES[args.target]
    destination.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=destination.parent) as temp:
        output = Path(temp) / destination.name
        pack = package_linux if args.target == 'linux' else package_windows
        pack(output, files)
        with output.open('rb') as stream:
            checksum = digest(stream)
        output.replace(destination)
    print(f'{checksum}  {destination.name}')


if __name__ == '__main__':
    try:
        main()
    except (OSError, ValueError, subprocess.CalledProcessError) as error:
        raise SystemExit(f'Packaging failed: {error}') from error
