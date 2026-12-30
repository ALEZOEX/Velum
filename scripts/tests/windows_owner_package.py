"""Private Windows owner-v2 ZIP and daemon checks for the manual hosted lab."""
import hashlib
import io
import json
import os
from pathlib import Path
import runpy
import secrets
import socket
import subprocess
import sys
import tempfile
import time
import urllib.request
import zipfile

sys.path.insert(0, str(Path(__file__).resolve().parent))
import windows_wireguard_tun as probe
from windows_runtime import require
import windows_runtime as runtime

ROOT = Path(__file__).resolve().parents[2]
WINTUN_SHA256 = '07c256185d6ee3652e09fa55c0b673e2624b565e02c4b9091c79ca7d2f24ef51'


def digest(path):
    with path.open('rb') as stream:
        return hashlib.file_digest(stream, 'sha256').hexdigest()


def pinned_zip(url, checksum):
    with urllib.request.urlopen(url, timeout=60) as response:
        payload = response.read(100 * 1024 * 1024 + 1)
    require(hashlib.sha256(payload).hexdigest() == checksum, 'Pinned ZIP checksum mismatch')
    return zipfile.ZipFile(io.BytesIO(payload))


def stage_dependencies(binaries):
    # The release fetcher calls POSIX fchmod. Reuse its pins on Windows and
    # copy only the fixed members, never extraction paths from a downloaded ZIP.
    pins = runpy.run_path(str(ROOT / 'scripts/fetch-xray.py'))
    url = f"https://github.com/XTLS/Xray-core/releases/download/v{pins['VERSION']}/Xray-windows-64.zip"
    with pinned_zip(url, pins['SHA256_WINDOWS']) as package:
        for member, name in [('xray.exe', 'xray.exe'), ('LICENSE', 'LICENSE.xray.exe')]:
            with (binaries / name).open('xb') as output:
                output.write(package.read(member))
    cache = Path(subprocess.check_output(['go', 'env', 'GOMODCACHE'], text=True).strip())
    dll = cache / 'github.com/sagernet/sing-tun@v0.7.3/internal/wintun/amd64/wintun.dll'
    with pinned_zip('https://www.wintun.net/builds/wintun-0.14.1.zip', WINTUN_SHA256) as package:
        require(dll.read_bytes() == package.read('wintun/bin/amd64/wintun.dll'), 'Unexpected Wintun DLL')
        with (binaries / 'LICENSE.wintun').open('xb') as output:
            output.write(package.read('wintun/LICENSE.txt'))


def stage_package(temp, binaries, bundle):
    folder = temp / 'velum-package'
    folder.mkdir()
    expected = {'sing-box.exe': os.environ['VELUM_OWNER_SHA256'],
                'velumd.exe': digest(binaries / 'velumd.exe'), 'xray.exe': digest(binaries / 'xray.exe')}
    require(digest(binaries / 'sing-box.exe') == expected['sing-box.exe'], 'Candidate changed before packaging')
    result = subprocess.check_output(
        [sys.executable, '-IB', ROOT / 'scripts/package-desktop.py', 'windows',
         '--bundle', bundle, '--bin-dir', binaries, '--output-dir', folder], text=True)
    archive = folder / 'velum-windows-x64.zip'
    archive.with_suffix('.zip.sha256').write_text(result, encoding='ascii')
    checksum = runtime.stage_packaged_engines(temp, include_xray=True)
    staged = temp / 'velum-windows-runtime'
    for name, wanted in expected.items():
        require(digest(staged / name) == wanted, 'Packaged executable differs from build')
    destination = temp / 'velum-owner-lab'
    require(not destination.exists(), 'Occupied owner lab directory')
    staged.rename(destination)
    return {'archive_sha256': checksum, 'daemon_sha256': expected['velumd.exe'],
            'core_sha256': expected['sing-box.exe'], 'xray_sha256': expected['xray.exe']}


def verify_status(status, supported):
    version = status.get('windowsTunOwnerVersion')
    require(status.get('state') == 'disconnected' and status.get('engineState') == 'stopped'
            and status.get('connectionPending') is False and status.get('tunAllowed') is True
            and status.get('xrayAvailable') is True
            and status.get('processRouteGuard') is supported and type(version) is int
            and version == (2 if supported else 0), 'Unexpected Windows TUN process capability')


def idle_status(daemon, core, temp, supported):
    # Do not send /connect or install a service. A fresh token and process
    # for each core avoid carrying a cached capability across the swap.
    with tempfile.TemporaryDirectory(dir=temp) as private:
        directory = Path(private)
        token = secrets.token_hex(32)
        token_file = directory / 'token'
        token_file.write_text(token, encoding='ascii')
        with socket.socket() as available:
            available.bind((runtime.LOOPBACK, runtime.API_PORT))
        with runtime.process([daemon, '--core', core, '--xray', daemon.with_name('xray.exe'),
                              '--token-file', token_file, '--tun'],
                             directory, quiet=True) as child:
            deadline = time.monotonic() + 20
            while True:
                require(child.poll() is None, 'Packaged daemon exited before readiness')
                try:
                    status = runtime.api(token, 'status')
                    break
                except ConnectionRefusedError:
                    require(time.monotonic() < deadline, 'Packaged daemon API did not become ready')
                    time.sleep(0.1)
            verify_status(status, supported)
            require(child.poll() is None, 'Packaged daemon exited during status check')
            return status['windowsTunOwnerVersion']


def run():
    require(probe.owner_mode() == 'release_candidate', 'Only the owner v2 candidate can be packaged')
    probe.check_host(owner_lab=True)
    temp = Path(os.environ['RUNNER_TEMP']).resolve(strict=True)
    binaries = ROOT / 'bin'
    stage_dependencies(binaries)
    evidence = stage_package(temp, binaries, ROOT / 'app/build/windows/x64/runner/Release')
    candidate = temp / 'velum-owner-lab/sing-box.exe'
    daemon = candidate.with_name('velumd.exe')
    stock = temp / 'velum-owner-stock/sing-box.exe'
    evidence['stock_core_sha256'] = os.environ['VELUM_STOCK_SHA256']
    require(stock.resolve(strict=True) == stock and
            digest(stock) == evidence['stock_core_sha256'] != evidence['core_sha256'],
            'Expected a separate ordinary Windows core')
    probe.check_owner_image(candidate, 'release_candidate')
    before = runtime.snapshot()
    runtime.check_baseline(before)
    try:
        evidence['stock_version'] = idle_status(daemon, stock, temp, False)
        probe.check_host(owner_lab=True)
        evidence['candidate_version'] = idle_status(daemon, candidate, temp, True)
    finally:
        runtime.wait_for_baseline(before)
        probe.check_host(owner_lab=True)
    probe.run(owner_lab=True)
    report = temp / 'velum-owner-lab.json'
    result = json.loads(report.read_text(encoding='utf-8'))
    require(result['owner_mode'] == 'release_candidate' and result['baseline_restored'] is True
            and result['core_sha256'] == evidence['core_sha256'] == digest(candidate)
            and digest(daemon) == evidence['daemon_sha256']
            and digest(daemon.with_name('xray.exe')) == evidence['xray_sha256'],
            'Packaged evidence changed during packet checks')
    result['package'] = evidence
    report.write_text(json.dumps(result, indent=2), encoding='utf-8')


if __name__ == '__main__':
    run()
