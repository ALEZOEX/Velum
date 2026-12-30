"""Run only the existing offline GUI smoke test on the private owner-v2 ZIP."""
import json
import os
from pathlib import Path
import subprocess
import sys

sys.path.insert(0, str(Path(__file__).resolve().parent))
import windows_wireguard_tun as probe
import windows_runtime as runtime
from windows_owner_package import digest
from windows_runtime import require

SCRIPT = Path(__file__).resolve().parents[1] / 'test-windows-desktop-ui.ps1'
SUCCESS = b'VELUM_WINDOWS_UI_SELECTION_AND_EXIT_OK'


def verify_package(report, archive):
    require(probe.owner_mode() == report.get('owner_mode') == 'release_candidate'
            and report.get('baseline_restored') is True
            and report.get('commit') == os.environ['GITHUB_SHA']
            and report.get('run') == os.environ['GITHUB_RUN_ID']
            and report.get('attempt') == os.environ['GITHUB_RUN_ATTEMPT'],
            'Expected the successful owner candidate report for this attempt')
    package = report['package']
    require('ui' not in package and type(package['stock_version']) is int
            and package['stock_version'] == 0 and type(package['candidate_version']) is int
            and package['candidate_version'] == 2
            and package['core_sha256'] == report['core_sha256'] == os.environ['VELUM_OWNER_SHA256']
            and package['stock_core_sha256'] == os.environ['VELUM_STOCK_SHA256'],
            'Missing or conflicting candidate capability evidence')
    checksum = package['archive_sha256']
    sidecar = archive.with_suffix('.zip.sha256')
    require(archive.resolve(strict=True) == archive and sidecar.resolve(strict=True) == sidecar
            and digest(archive) == checksum
            and sidecar.read_text(encoding='ascii').strip() == f'{checksum}  {archive.name}',
            'The private GUI archive does not match the packet test')
    return checksum


def exercise(checksum):
    powershell = Path(os.environ['SystemRoot']) / 'System32/WindowsPowerShell/v1.0/powershell.exe'
    # Never relay client output, user data or diagnostics to the artifact.
    result = subprocess.run(
        [powershell, '-NoProfile', '-NonInteractive', '-File', SCRIPT, '-ConfirmDisposable', '-OwnerCandidate'],
        env=dict(os.environ, VELUM_OWNER_UI_SHA256=checksum), stdin=subprocess.DEVNULL,
        stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=250)
    markers = [line for line in result.stdout.splitlines() if line.startswith(b'VELUM_')]
    require(result.returncode == 0 and markers == [b'VELUM_OWNER_UI_ZIP ' + checksum.encode('ascii'), SUCCESS],
            f'Private GUI selection, clean exit or cleanup not confirmed (exit {result.returncode})')


def run():
    require(probe.owner_mode() == 'release_candidate', 'Private ZIP requires the owner candidate')
    probe.check_host(owner_lab=True)
    temp = Path(os.environ['RUNNER_TEMP']).resolve(strict=True)
    archive = temp / 'velum-package/velum-windows-x64.zip'
    path = temp / 'velum-owner-lab.json'
    require(path.resolve(strict=True) == path, 'Unexpected owner report path')
    raw = path.read_bytes()
    report = json.loads(raw)
    checksum = verify_package(report, archive)
    before = runtime.snapshot()
    runtime.check_baseline(before)
    try:
        exercise(checksum)
    finally:
        probe.check_host(owner_lab=True)
        runtime.wait_for_baseline(before)
    require(path.read_bytes() == raw and verify_package(report, archive) == checksum,
            'Owner report or archive changed during the GUI check')
    report['package']['ui'] = {'archive_sha256': checksum, 'selection': [0, 50], 'clean_exit': True}
    path.write_text(json.dumps(report, indent=2), encoding='utf-8')
    print(SUCCESS.decode('ascii'), checksum)


if __name__ == '__main__':
    run()
