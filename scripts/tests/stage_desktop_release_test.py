#!/usr/bin/env python3
"""Prove a missing, stale or failed Windows probe cannot stage an alpha."""
import hashlib
import json
from pathlib import Path
import subprocess
import tempfile
import unittest

SCRIPT = Path(__file__).resolve().parents[1] / 'stage-desktop-release.sh'
COMMIT = 'a' * 40


class ReleaseTest(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.out = self.root / 'out'
        for target, ext in [('linux', 'tar.gz'), ('windows', 'zip')]:
            package = self.root / f'desktop-{target}' / f'velum-{target}-x64.{ext}'
            package.parent.mkdir()
            package.write_bytes(target.encode())
            digest = hashlib.sha256(package.read_bytes()).hexdigest()
            package.with_name(package.name + '.sha256').write_bytes(
                f'{digest}  {package.name}\r\n'.encode())
        for probe in ('proxy', 'wintun', 'xhttp', 'wireguard'):
            report = self.root / f'windows-zip-{probe}' / f'velum-runtime-{probe}.json'
            report.parent.mkdir()
            data = dict(case=probe, passed=True, commit=COMMIT, archive_sha256=digest, checks=['traffic'])
            if probe == 'xhttp':
                self.report = report
            if probe == 'wireguard':
                self.wg_report = report
                data['sha256'] = {'sing-box.exe': 'c' * 64, 'velumd.exe': 'd' * 64}
                data['sessions'] = [
                    dict(shutdown=case, traffic=['http4', 'udp4', 'http6', 'udp6'],
                         child_stopped=True, outer_sent=6, outer_received=9)
                    for case in ('disconnect', 'kill')
                ]
            report.write_text(json.dumps(data))

    def stage(self, success=False):
        result = subprocess.run(['bash', SCRIPT, self.root, self.out, COMMIT],
                                capture_output=True, timeout=10)
        self.assertEqual(result.returncode == 0, success, result.stderr)
        self.assertEqual(self.out.exists(), success)

    def test_exact_bytes(self):
        self.stage(True)
        self.assertEqual((self.out / 'velum-windows-x64.zip').read_bytes(), b'windows')
        self.assertEqual((self.out / 'velum-linux-x64.tar.gz').read_bytes(), b'linux')

    def test_mismatch_and_missing(self):
        original = json.loads(self.report.read_text())
        for key, value in [('commit', 'b' * 40), ('case', 'wintun'), ('passed', False),
                           ('archive_sha256', 'f' * 64), ('checks', [])]:
            with self.subTest(key=key):
                self.report.write_text(json.dumps({**original, key: value}))
                self.stage()
        self.report.unlink()
        self.stage()

    def test_changed_archive(self):
        (self.root / 'desktop-linux/velum-linux-x64.tar.gz').write_bytes(b'changed')
        self.stage()

    def test_wireguard_report_required_for_the_same_build(self):
        original = json.loads(self.wg_report.read_text())
        for key, value in [('commit', 'b' * 40), ('case', 'proxy'), ('passed', False),
                           ('archive_sha256', 'f' * 64), ('checks', []), ('sha256', {}),
                           ('sessions', original['sessions'][:1])]:
            with self.subTest(key=key):
                self.wg_report.write_text(json.dumps({**original, key: value}))
                self.stage()
        self.wg_report.unlink()
        self.stage()

    def test_wireguard_incomplete_traffic_or_teardown(self):
        original = self.wg_report.read_text()
        for index in (0, 1):
            for key, value in [('shutdown', 'other'), ('traffic', ['http4', 'udp4', 'http6']),
                               ('child_stopped', False), ('outer_sent', 3), ('outer_received', '99')]:
                with self.subTest(index=index, key=key):
                    data = json.loads(original)
                    data['sessions'][index][key] = value
                    self.wg_report.write_text(json.dumps(data))
                    self.stage()


if __name__ == '__main__':
    unittest.main()
