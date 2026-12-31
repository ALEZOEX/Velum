#!/usr/bin/env python3
"""Exercise desktop release staging with inert archives and Windows reports."""
import hashlib
import io
import json
import os
from pathlib import Path
import stat
import struct
import subprocess
import tarfile
import tempfile
import unittest
import warnings
import zipfile

SCRIPT = Path(__file__).resolve().parents[1] / 'stage-desktop-release.sh'
COMMIT = 'a' * 40
STAMP = f'\nbuild\tvcs.revision={COMMIT}\n'.encode()
BINARIES = {'bin/velumd.exe': b'daemon' + STAMP, 'bin/sing-box.exe': b'core', 'bin/xray.exe': b'xray'}
LINUX_EXECUTABLES = ('bundle/velum', 'bundle/bin/sing-box', 'bundle/bin/xray')


class ReleaseTest(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.out = self.root / 'out'
        self.linux = self.root / 'desktop-linux/velum-linux-x64.tar.gz'
        self.linux.parent.mkdir()
        self.write_tar([('bundle/bin/velumd', b'linux' + STAMP)])
        self.windows = self.root / 'desktop-windows/velum-windows-x64.zip'
        self.windows.parent.mkdir()
        self.reports = {}
        self.write_zip(BINARIES.items())
        for probe in ('proxy', 'wintun', 'xhttp', 'wireguard', 'vision', 'scm'):
            report = self.root / f'windows-zip-{probe}' / f'velum-runtime-{probe}.json'
            report.parent.mkdir()
            self.reports[probe] = report
            hashes = {Path(path).name: hashlib.sha256(payload).hexdigest() for path, payload in BINARIES.items()
                      if probe in ('xhttp', 'scm') or path != 'bin/xray.exe'}
            data = dict(case=probe, passed=True, commit=COMMIT, archive_sha256=self.zip_digest,
                        sha256=hashes, checks=['traffic'])
            if probe == 'xhttp':
                self.report = report
            if probe == 'scm':
                data.update(previous_commit=Path(__file__).with_name('windows-upgrade-baseline.txt')
                            .read_text(encoding='ascii').strip(),
                            previous_daemon_sha256=hashlib.sha256(b'previous-daemon').hexdigest(),
                            upgrade_verified=True)
                data['checks'] = [
                    'install: exact ZIP images, idle API with initial token and two HTTP 401 responses',
                    'SCM automatically restarted the ZIP service: new process, idle API '
                    'with initial token and two HTTP 401 responses',
                    'install: verified uninstall with retained token',
                    'reinstall: exact ZIP images, idle API with initial token and two HTTP 401 responses',
                    'reinstall: verified uninstall with retained token',
                    'service tree absent, final routes, DNS and test adapter match baseline',
                ]
            if probe == 'vision':
                data['checks'] = [
                    f'{flow} via SOCKS5 and VLESS Vision/REALITY, child and peer socket owners checked'
                    for flow in ('http', 'udp', 'dns')
                ] + ['daemon child exited, profile cleared and mixed listener closed',
                     'final routes, DNS and test adapter match baseline']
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

    def write_tar(self, entries, *, omit=None, mode=0o755):
        with tarfile.open(self.linux, 'w:gz') as package:
            for name in LINUX_EXECUTABLES:
                if name != omit:
                    member = tarfile.TarInfo(name)
                    member.mode = 0o755
                    member.size = 1
                    package.addfile(member, io.BytesIO(b'x'))
            for name, body in entries:
                member = tarfile.TarInfo(name)
                member.mode = mode
                member.size = len(body)
                package.addfile(member, io.BytesIO(body))
        self.checksum(self.linux)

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
        self.assertEqual((self.out / self.linux.name).read_bytes(), self.linux.read_bytes())
        self.assertEqual((self.out / 'SHA256SUMS').read_text(),
                         f'{hashlib.sha256(self.linux.read_bytes()).hexdigest()}  {self.linux.name}\n'
                         f'{self.zip_digest}  {self.windows.name}\n')

    def test_relative_output_ignores_cdpath(self):
        other = self.root / 'other'
        shadow = other / 'dist'
        shadow.mkdir(parents=True)
        existing = shadow / 'SHA256SUMS'
        existing.write_bytes(b'previous release')
        result = subprocess.run(['bash', SCRIPT, '.', 'dist', COMMIT], cwd=self.root,
                                env={**os.environ, 'CDPATH': str(other)}, capture_output=True, timeout=10)
        self.assertEqual(existing.read_bytes(), b'previous release')
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertTrue((self.root / 'dist/SHA256SUMS').is_file())

    def replace_windows_daemon_and_hashes(self, body):
        self.write_zip({**BINARIES, 'bin/velumd.exe': body}.items())
        for path in self.reports.values():
            report = json.loads(path.read_text())
            report['sha256']['velumd.exe'] = hashlib.sha256(body).hexdigest()
            path.write_text(json.dumps(report))

    def test_hash_covers_the_last_block_and_no_executables_are_extracted(self):
        self.replace_windows_daemon_and_hashes(b'x' * (1024 * 1024 - 15) + STAMP + b'end')
        self.write_tar([('bundle/bin/velumd', STAMP + STAMP)])
        self.stage(True)
        self.assertFalse(list(self.root.rglob('*.exe')))
        self.assertFalse(list(self.root.rglob('velumd')))

    def test_mismatch_and_missing(self):
        for probe, path in self.reports.items():
            original = json.loads(path.read_text())
            for key, value in [('commit', 'b' * 40), ('case', 'unknown'), ('passed', False),
                               ('archive_sha256', 'f' * 64), ('checks', [])]:
                with self.subTest(probe=probe, key=key):
                    path.write_text(json.dumps({**original, key: value}))
                    self.stage()
            with self.subTest(probe=probe, missing=True):
                path.unlink()
                self.stage()
            path.write_text(json.dumps(original))

    def test_changed_archive(self):
        for path in (self.linux, self.windows):
            with self.subTest(path=path.name):
                original = path.read_bytes()
                path.write_bytes(b'changed')
                self.stage()
                path.write_bytes(original)

    def test_checksum_is_one_exact_record(self):
        for path in (self.linux, self.windows):
            checksum = path.with_suffix(path.suffix + '.sha256')
            original = checksum.read_bytes()
            for injected in (b'\r', b'\x00', b'\n'):
                with self.subTest(path=path.name, injected=injected):
                    checksum.write_bytes(original[:10] + injected + original[10:])
                    self.stage()
            checksum.write_bytes(original)

    def test_linux_requires_runnable_bundle(self):
        daemon = ('bundle/bin/velumd', STAMP)
        for options in ({'omit': 'bundle/bin/xray'}, {'mode': 0o644}, {'mode': 0o4755}):
            with self.subTest(options=options):
                self.write_tar([daemon], **options)
                self.stage()
        self.write_tar([daemon, ('bundle/bin/xray', b'replacement')])
        self.stage()
        self.write_tar([daemon, ('outside', b'x')])
        self.stage()
        self.write_tar([daemon, ('bundle/bin', b'file')])
        self.stage()

    def test_linux_daemon_revision_even_with_updated_checksum(self):
        daemon = 'bundle/bin/velumd'
        other = STAMP.replace(b'a' * 40, b'b' * 40)
        for entries in ([(daemon, other)], [(daemon, STAMP + other)], [(daemon, b'no revision')],
                        [('bundle/bin/other', STAMP)], [(daemon, STAMP), (daemon, STAMP)]):
            with self.subTest(entries=entries):
                self.write_tar(entries)
                self.stage()

    def test_revision_requires_a_complete_line_and_consistent_copies(self):
        for body in (b'not-' + STAMP[1:], STAMP + STAMP[:-2] + b'\n', STAMP + STAMP[:-1]):
            with self.subTest(body=body):
                self.write_tar([('bundle/bin/velumd', body)])
                self.stage()

    def test_windows_daemon_revision_even_with_matching_hashes_in_all_reports(self):
        body = STAMP.replace(b'a' * 40, b'b' * 40)
        self.replace_windows_daemon_and_hashes(body)
        self.stage()

    def test_report_must_describe_checks(self):
        original = json.loads(self.report.read_text())
        for checks in ([False], [' '], ['traffic', None]):
            with self.subTest(checks=checks):
                self.report.write_text(json.dumps({**original, 'checks': checks}))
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

    def test_windows_file_cannot_also_be_an_extraction_directory(self):
        for conflict in ('BIN', 'Bin/Velumd.exe/child'):
            with self.subTest(path=conflict):
                self.write_zip([*BINARIES.items(), (conflict, b'file')])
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

    def test_vision_requires_all_transports_and_cleanup(self):
        path = self.reports['vision']
        data = json.loads(path.read_text())
        for missing in data['checks']:
            with self.subTest(missing=missing):
                path.write_text(json.dumps({**data, 'checks': [s for s in data['checks'] if s != missing]}))
                self.stage()

    def test_scm_requires_lifecycle_and_cleanup_on_the_exact_zip(self):
        path = self.reports['scm']
        data = json.loads(path.read_text())
        path.unlink()
        with self.subTest(missing='report'):
            self.stage()
        for check in data['checks']:
            with self.subTest(missing=check):
                path.write_text(json.dumps({**data, 'checks': [c for c in data['checks'] if c != check]}))
                self.stage()
        for field, value in (('commit', 'b' * 40), ('archive_sha256', 'f' * 64), ('passed', False),
                             ('sha256', {**data['sha256'], 'xray.exe': 'c' * 64})):
            with self.subTest(changed=field):
                path.write_text(json.dumps({**data, field: value}))
                self.stage()

    def test_scm_requires_verified_upgrade_from_distinct_pinned_service(self):
        path = self.reports['scm']
        data = json.loads(path.read_text())
        for field, value in (('previous_commit', COMMIT), ('previous_daemon_sha256', 'not-a-digest'),
                             ('previous_daemon_sha256', data['sha256']['velumd.exe']),
                             ('previous_daemon_sha256', None), ('upgrade_verified', False),
                             ('upgrade_verified', 1), ('upgrade_verified', 'true')):
            with self.subTest(field=field, value=value):
                path.write_text(json.dumps({**data, field: value}))
                self.stage()

    def test_wireguard_requires_both_sessions(self):
        data = json.loads(self.wg_report.read_text())
        data['sessions'].pop()
        self.wg_report.write_text(json.dumps(data))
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
