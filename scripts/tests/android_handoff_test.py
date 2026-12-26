#!/usr/bin/env python3
"""Exercise the offline unsigned handoff with synthetic bytes only."""
import hashlib
import importlib.util
from pathlib import Path
import stat
import struct
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch
import warnings
import zipfile
import zlib


SCRIPT = Path(__file__).resolve().parents[1] / 'verify-android-handoff.py'
spec = importlib.util.spec_from_file_location('handoff', SCRIPT)
handoff = importlib.util.module_from_spec(spec)
spec.loader.exec_module(handoff)
COMMIT = 'abcd' * 10
ARM = 'app-arm64-v8a-release.apk'
X86 = 'app-x86_64-release.apk'


def sha(data):
    return hashlib.sha256(data).hexdigest()


class HandoffTest(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory(prefix='handoff test ')
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.archive = self.root / 'artifact.zip'
        self.output = self.root / 'new splits'
        self.files = {'SOURCE_COMMIT': (COMMIT + '\n').encode(), ARM: b'arm', X86: b'x86'}
        self.write_sums()

    def write_sums(self):
        self.files.pop('SHA256SUMS', None)
        self.files['SHA256SUMS'] = ''.join(
            f'{sha(data)}  {name}\n' for name, data in self.files.items()).encode()

    def pack(self, entries=None, compression=zipfile.ZIP_STORED):
        with zipfile.ZipFile(self.archive, 'w', compression) as archive:
            for name, data in self.files.items() if entries is None else entries:
                archive.writestr(name, data)

    def invoke(self, *, digest=None, commit=COMMIT, success=False):
        result = subprocess.run(
            [sys.executable, '-IB', SCRIPT, '--archive', self.archive,
             '--sha256', digest or sha(self.archive.read_bytes()), '--commit', commit,
             '--output', self.output], text=True, capture_output=True)
        self.assertEqual(result.returncode == 0, success, result.stderr)
        self.assertNotIn('Traceback', result.stderr)
        return result.stderr

    def reject(self, **kwargs):
        error = self.invoke(**kwargs)
        self.assertFalse(self.output.exists())
        return error

    def test_exact_workflow_files(self):
        self.files[X86] = b'x86' * (1024 * 1024)
        self.write_sums()
        self.pack(reversed(list(self.files.items())), zipfile.ZIP_DEFLATED)
        self.invoke(success=True)
        self.assertEqual({p.name: p.read_bytes() for p in self.output.iterdir()}, self.files)

    def test_digest_before_parsing_and_full_commit(self):
        self.archive.write_bytes(b'not a ZIP')
        self.assertIn('SHA-256 mismatch', self.reject(digest='0' * 64))
        self.reject()
        self.pack()
        self.reject(digest='0' * 63)
        self.reject(commit=COMMIT[:12])
        self.reject(commit='0' * 40)

    def test_manifest_is_exact_and_covers_all_three_files(self):
        sums = self.files['SHA256SUMS']
        lines = sums.splitlines(keepends=True)
        for invalid in [b''.join(lines[1:]), sums + lines[1], sums.replace(b'app-', b'../'),
                        sums.replace(b'  ', b' *'), sums.replace(sha(self.files[ARM]).encode(), b'f' * 64),
                        sums.replace(sha(self.files['SOURCE_COMMIT']).encode(), b'f' * 64)]:
            with self.subTest(invalid=invalid):
                self.files['SHA256SUMS'] = invalid
                self.pack()
                self.reject()
        self.files['SHA256SUMS'] = sums
        self.files[X86] = b'changed'
        self.pack()
        self.reject()

    def test_only_exact_regular_members(self):
        entries = list(self.files.items())
        link = zipfile.ZipInfo(ARM)
        link.external_attr = (stat.S_IFLNK | 0o777) << 16
        for invalid in [entries[:-1], entries + [('extra', b'x')],
                        entries + [entries[0]], entries[:1] + [(link, b'arm')] + entries[2:],
                        entries[:1] + [('../outside', b'arm')] + entries[2:]]:
            with self.subTest(invalid=invalid), warnings.catch_warnings():
                warnings.filterwarnings('ignore', message='Duplicate name')
                self.pack(invalid)
                self.reject()
                self.assertFalse((self.root / 'outside').exists())
        self.pack(entries[:1] + [(ARM + '!', b'arm')] + entries[2:])
        raw = self.archive.read_bytes().replace(ARM.encode() + b'!', ARM.encode() + b'\0')
        self.archive.write_bytes(raw)
        self.assertIn('expected exactly', self.reject())

    def test_deflated_member_cannot_hide_data_after_declared_size(self):
        for name, prefix in self.files.items():
            with self.subTest(name=name):
                self.pack({**self.files, name: prefix + b'extra'}.items(), zipfile.ZIP_DEFLATED)
                raw = bytearray(self.archive.read_bytes())
                entry = raw.index(name.encode(), raw.index(b'PK\x01\x02')) - 46
                struct.pack_into('<I', raw, entry + 16, zlib.crc32(prefix))
                struct.pack_into('<I', raw, entry + 24, len(prefix))
                self.archive.write_bytes(raw)
                self.reject()

    def test_oversized_central_directory(self):
        self.pack()
        raw = bytearray(self.archive.read_bytes())
        raw[-10:-6] = (3 * 1024 * 1024).to_bytes(4, 'little')
        self.archive.write_bytes(bytes(3 * 1024 * 1024) + raw)
        self.assertIn('oversized ZIP metadata', self.reject())

    def test_size_limits(self):
        self.pack()
        with patch.object(handoff, 'ARCHIVE_LIMIT', 8), tempfile.TemporaryFile() as copy:
            with self.assertRaisesRegex(ValueError, 'too large'):
                handoff.snapshot(self.archive, copy, sha(self.archive.read_bytes()))
        with patch.dict(handoff.LIMITS, {ARM: 2}), zipfile.ZipFile(self.archive) as archive:
            with self.assertRaisesRegex(ValueError, 'invalid size'):
                handoff.verify(archive, COMMIT)

    def test_output_must_be_new_even_when_empty_or_symlink(self):
        self.pack()
        self.output.mkdir()
        self.invoke()
        self.assertEqual(list(self.output.iterdir()), [])
        self.output.rmdir()
        self.output.symlink_to(self.root, target_is_directory=True)
        self.invoke()
        self.assertTrue(self.output.is_symlink())
        self.assertFalse((self.root / ARM).exists())

    def test_partial_write_cleanup(self):
        self.pack()
        with zipfile.ZipFile(self.archive) as archive, patch.object(
                handoff.shutil, 'copyfileobj', side_effect=[None, OSError('disk full')]):
            with self.assertRaisesRegex(OSError, 'disk full'):
                handoff.extract(archive, self.output)
        self.assertFalse(self.output.exists())

    def test_cleanup_keeps_unrelated_files(self):
        self.pack()

        def insert_file(*args):
            (self.output / 'unrelated').write_bytes(b'keep')
            raise OSError('disk full')

        with zipfile.ZipFile(self.archive) as archive, patch.object(
                handoff.shutil, 'copyfileobj', side_effect=insert_file):
            with self.assertRaisesRegex(OSError, 'disk full'):
                handoff.extract(archive, self.output)
        self.assertEqual({p.name: p.read_bytes() for p in self.output.iterdir()},
                         {'unrelated': b'keep'})


if __name__ == '__main__':
    unittest.main()
