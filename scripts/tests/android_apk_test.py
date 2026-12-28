#!/usr/bin/env python3
"""Exercise the Android package checker with inert in-memory ZIP files."""
import importlib.util
import io
from pathlib import Path
import stat
import struct
import unittest
import warnings
import zipfile
import zlib


spec = importlib.util.spec_from_file_location('checker', Path(__file__).resolve().parents[1] / 'check-android-apk.py')
checker = importlib.util.module_from_spec(spec)
spec.loader.exec_module(checker)

KERNEL = 'assets/flutter_assets/kernel_blob.bin'
LAB_CA = b'velum-hy2-lab-ca.pem'
MACHINES = {'arm64-v8a': 183, 'x86_64': 62}


def components(release=False, abi=None):
    files = {'AndroidManifest.xml': b'manifest', 'classes.dex': b'dex'}
    if not release:
        files[KERNEL] = b'kernel'
    for arch in ([abi] if abi else MACHINES):
        header = bytearray(64)
        header[:7] = b'\x7fELF\x02\x01\x01'
        struct.pack_into('<HH', header, 16, 3, MACHINES[arch])
        for lib in ('velum', 'flutter', 'app') if release else ('velum', 'flutter'):
            files[f'lib/{arch}/lib{lib}.so'] = bytes(header)
    return files


def archive(files, extra=(), compression=zipfile.ZIP_STORED):
    stream = io.BytesIO()
    with zipfile.ZipFile(stream, 'w', compression) as apk:
        for name, data in (*files.items(), *extra):
            apk.writestr(name, data)
    return stream


class AndroidApkTest(unittest.TestCase):
    def test_geo_lab_marker(self):
        for release in (False, True):
            files = components(release)
            files["lib/x86_64/libvelum.so"] += b"/data/user/0/app.velum/no_backup/velum-geo-lab.pem"
            with self.assertRaisesRegex(ValueError, "lab trust configuration"):
                checker.check_apk(archive(files), release)

    def test_normal_debug_release_and_splits(self):
        for release, abi in ((False, None), (True, None), (True, 'arm64-v8a'), (True, 'x86_64')):
            with self.subTest(release=release, abi=abi):
                apk = archive(components(release, abi), [('lib/', b''), ('assets/', b'')], zipfile.ZIP_DEFLATED)
                checker.check_apk(apk, release, abi)

    def test_variant_and_abi_requirements(self):
        for name, payload, reason in (
                ('lib/arm64-v8a/libapp.so', None, 'missing APK'),
                ('classes.dex', b'', 'empty APK'),
                (KERNEL, b'debug', 'non-release'),
                ('lib/arm64-v8a/libvelum.so', components()['lib/x86_64/libvelum.so'], 'ELF64'),
                ('lib/arm64-v8a/libbad.so', b'short', 'ELF64'),
                ('lib/x86_64/libflutter.so', components()['lib/x86_64/libflutter.so'], 'unexpected ABI')):
            with self.subTest(name=name):
                files = components(True, 'arm64-v8a')
                if payload is None:
                    del files[name]
                else:
                    files[name] = payload
                with self.assertRaisesRegex(ValueError, reason):
                    checker.check_apk(archive(files), True, 'arm64-v8a')

    def test_no_lab_trust_in_any_packaged_variant(self):
        for release in (False, True):
            for name, data in (('assets/' + LAB_CA.decode(), b'fixture'),
                               ('assets/VELUM-SUBSCRIPTION-LAB.PEM', b'fixture'),
                               ('assets/VELUM-PROBE-LAB.PEM', b'fixture'),
                               ('lib/x86_64/libvelum.so', bytes(1024 * 1024 - 7) + b'velum-probe-lab.pem'),
                               ('assets/https', bytes(1024 * 1024 - 22) + b'velum-subscription-lab.pem'),
                               ('classes2.dex', b'prefix' + LAB_CA),
                               ('assets/fixture', bytes(1024 * 1024 - 4) + LAB_CA + b'suffix'),
                               ('lib/arm64-v8a/libvelum.so', components()['lib/arm64-v8a/libvelum.so'][:56] + LAB_CA)):
                with self.subTest(release=release, name=name):
                    files = components(release)
                    files[name] = data
                    with self.assertRaisesRegex(ValueError, 'lab'):
                        checker.check_apk(archive(files, compression=zipfile.ZIP_DEFLATED), release)

    def test_no_aliases_or_file_directory_collisions(self):
        for name in ('/classes.dex', './classes.dex', 'assets//file', 'assets/../file',
                     'assets\\file', 'C:/file', 'assets/bad\nname', 'classes.dex/', 'assets',
                     'classes.dex/nested'):
            with self.subTest(name=name), self.assertRaisesRegex(ValueError, 'ZIP'):
                checker.check_apk(archive(components(), [(name, b'')]))
        with warnings.catch_warnings():
            warnings.simplefilter('ignore', UserWarning)
            duplicate = archive(components(), [('classes.dex', b'second')])
        with self.assertRaisesRegex(ValueError, 'duplicate ZIP'):
            checker.check_apk(duplicate)

    def test_no_truncated_zip_names(self):
        raw = archive(components(), [('tailXhidden', b'data')]).getvalue()
        with self.assertRaisesRegex(ValueError, 'ZIP'):
            checker.check_apk(io.BytesIO(raw.replace(b'tailXhidden', b'tail\0hidden')))

    def test_no_links_or_ambiguous_directory_entries(self):
        link = zipfile.ZipInfo('assets/link')
        link.create_system = 3
        link.external_attr = (stat.S_IFLNK | 0o777) << 16
        directory = zipfile.ZipInfo('assets/path')
        directory.external_attr = 0x10  # DOS directory bit on a file.
        for name in (link, directory, 'assets/path/'):
            with self.subTest(name=name), self.assertRaisesRegex(ValueError, 'ZIP'):
                checker.check_apk(archive(components(), [(name, b'payload')]))

    def test_stored_data_must_have_matching_sizes(self):
        raw = bytearray(archive(components()).getvalue())
        for offset in (22, raw.index(b'PK\x01\x02') + 24):
            struct.pack_into('<I', raw, offset, len(b'manifest') + 1)
        with self.assertRaisesRegex(ValueError, 'size'):
            checker.check_apk(io.BytesIO(raw))

    def test_crc_checked_even_for_optional_assets(self):
        raw = archive(components(), [('assets/optional', b'valid payload')]).getvalue()
        with self.assertRaisesRegex((ValueError, zipfile.BadZipFile), 'CRC|checksum'):
            checker.check_apk(io.BytesIO(raw.replace(b'valid payload', b'wrong payload')))

    def test_incorrect_uncompressed_size_with_valid_crc(self):
        raw = bytearray(archive(components(), compression=zipfile.ZIP_DEFLATED).getvalue())
        # Both headers overstate the manifest length. Its actual content and CRC still match.
        for offset in (22, raw.index(b'PK\x01\x02') + 24):
            struct.pack_into('<I', raw, offset, len(b'manifest') + 1)
        with self.assertRaisesRegex(ValueError, 'size'):
            checker.check_apk(io.BytesIO(raw))

    def test_deflated_content_must_not_be_clipped_to_a_valid_prefix(self):
        files = components()
        files['AndroidManifest.xml'] += LAB_CA
        raw = bytearray(archive(files, compression=zipfile.ZIP_DEFLATED).getvalue())
        # Advertise only the prefix in both headers, with its matching CRC.
        for offset in (14, raw.index(b'PK\x01\x02') + 16):
            struct.pack_into('<I', raw, offset, zlib.crc32(b'manifest'))
            struct.pack_into('<I', raw, offset + 8, len(b'manifest'))
        with self.assertRaisesRegex((ValueError, zipfile.BadZipFile), 'CRC|size'):
            checker.check_apk(io.BytesIO(raw))


if __name__ == '__main__':
    unittest.main()
