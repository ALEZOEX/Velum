#!/usr/bin/env python3
"""Prove a missing, stale or failed Windows probe cannot stage an alpha."""
import hashlib
import json
from pathlib import Path
import stat
import struct
import subprocess
import tempfile
import unittest
import warnings
import zipfile

SCRIPT = Path(__file__).resolve().parents[1] / 'stage-desktop-release.sh'
COMMIT = 'a' * 40
BINARIES = {'bin/velumd.exe': b'daemon', 'bin/sing-box.exe': b'core', 'bin/xray.exe': b'xray'}


class ReleaseTest(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.out = self.root / 'out'
        linux = self.root / 'desktop-linux/velum-linux-x64.tar.gz'
        linux.parent.mkdir()
        linux.write_bytes(b'linux')
        self.checksum(linux)
        self.windows = self.root / 'desktop-windows/velum-windows-x64.zip'
        self.windows.parent.mkdir()
        self.reports = {}
        self.write_zip(BINARIES.items())
        for probe in ('proxy', 'wintun', 'xhttp', 'wireguard'):
            report = self.root / f'windows-zip-{probe}' / f'velum-runtime-{probe}.json'
            report.parent.mkdir()
            self.reports[probe] = report
            hashes = {Path(path).name: hashlib.sha256(payload).hexdigest() for path, payload in BINARIES.items()
                      if probe == 'xhttp' or path != 'bin/xray.exe'}
            data = dict(case=probe, passed=True, commit=COMMIT, archive_sha256=self.zip_digest,
                        sha256=hashes, checks=['traffic'])
            if probe == 'xhttp':
                self.report = report
            if probe == 'wireguard':
                self.wg_report = report
                data['sessions'] = [
                    dict(shutdown=case, traffic=['http4', 'udp4', 'http6', 'udp6'],
                         child_stopped=True, outer_sent=6, outer_received=9)
                    for case in ('disconnect', 'kill')
                ]
            report.write_text(json.dumps(data))

    @staticmethod
    def checksum(package):
        digest = hashlib.sha256(package.read_bytes()).hexdigest()
        package.with_name(package.name + '.sha256').write_bytes(f'{digest}  {package.name}\r\n'.encode())
        return digest

    def write_zip(self, entries):
        with zipfile.ZipFile(self.windows, 'w', compression=zipfile.ZIP_DEFLATED) as package:
            for path, data in entries:
                package.writestr(path, data)
        self.refresh_zip_hash()

    def refresh_zip_hash(self):
        # Keep the archive checksum and every report's archive_sha256 valid.
        # Only the inner executable hashes and ZIP structure remain under test.
        self.zip_digest = self.checksum(self.windows)
        for path in self.reports.values():
            data = json.loads(path.read_text())
            data['archive_sha256'] = self.zip_digest
            path.write_text(json.dumps(data))

    def stage(self, success=False):
        result = subprocess.run(['bash', SCRIPT, self.root, self.out, COMMIT],
                                cwd=self.root, capture_output=True, timeout=10)
        self.assertEqual(result.returncode == 0, success, result.stderr)
        self.assertEqual(self.out.exists(), success)
        return result.stderr

    def test_exact_bytes(self):
        self.stage(True)
        self.assertEqual((self.out / 'velum-windows-x64.zip').read_bytes(), self.windows.read_bytes())
        self.assertEqual((self.out / 'velum-linux-x64.tar.gz').read_bytes(), b'linux')

    def test_hash_covers_the_last_block_and_no_executables_are_extracted(self):
        body = b'x' * (1024 * 1024) + b'end'
        self.write_zip({**BINARIES, 'bin/velumd.exe': body}.items())
        for path in self.reports.values():
            report = json.loads(path.read_text())
            report['sha256']['velumd.exe'] = hashlib.sha256(body).hexdigest()
            path.write_text(json.dumps(report))
        self.stage(True)
        self.assertFalse(list(self.root.rglob('*.exe')))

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

    def test_exact_engine_hashes_required_in_every_report(self):
        for probe, path in self.reports.items():
            original = path.read_text()
            report = json.loads(original)
            hashes = report['sha256']
            for name in hashes:
                with self.subTest(probe=probe, changed=name):
                    report['sha256'] = {**hashes, name: 'b' * 64}
                    path.write_text(json.dumps(report))
                    self.stage()
            for replacement in ({}, {**hashes, 'unexpected.exe': 'b' * 64}):
                with self.subTest(probe=probe, keys=list(replacement)):
                    report['sha256'] = replacement
                    path.write_text(json.dumps(report))
                    self.stage()
            path.write_text(original)

    def test_substituted_or_missing_binary_even_with_a_matching_zip_digest(self):
        for name in BINARIES:
            with self.subTest(name=name, issue='changed'):
                self.write_zip({**BINARIES, name: b'replaced'}.items())
                self.stage()
            with self.subTest(name=name, issue='missing'):
                self.write_zip((key, value) for key, value in BINARIES.items() if key != name)
                self.stage()

    def test_duplicate_windows_paths_even_when_content_is_identical(self):
        for duplicate in ('bin/velumd.exe', 'BIN/VELUMD.EXE', 'bin\\velumd.exe', 'bin/velumd.exe.'):
            with self.subTest(path=duplicate), warnings.catch_warnings():
                warnings.filterwarnings('ignore', 'Duplicate name', UserWarning)
                self.write_zip([*BINARIES.items(), (duplicate, BINARIES['bin/velumd.exe'])])
                self.stage()

    def test_symlink_with_the_same_digest_is_not_an_executable(self):
        link = zipfile.ZipInfo('bin/velumd.exe')
        link.external_attr = (stat.S_IFLNK | 0o777) << 16
        self.write_zip((link if name == link.filename else name, data) for name, data in BINARIES.items())
        self.stage()

    def test_oversized_executable_rejected_before_decompression(self):
        # Alter only the central directory's declared size. No large fixture.
        data = bytearray(self.windows.read_bytes())
        struct.pack_into('<I', data, data.index(b'PK\x01\x02') + 24, 1 << 30)
        self.windows.write_bytes(data)
        self.refresh_zip_hash()
        self.assertIn(b'size limit', self.stage())

    def test_duplicate_fields_and_oversized_reports(self):
        original = self.report.read_text()
        self.report.write_text('{"passed":false,' + original[1:])
        self.stage()
        self.report.write_text(' ' * 65536 + original)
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
