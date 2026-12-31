"""Use inert split archives and the pinned llvm-readelf output format."""
import os
from pathlib import Path
import subprocess
import tempfile
import unittest
import zipfile


ROOT = Path(__file__).resolve().parents[2]
CHECK = ROOT / 'scripts/check-android-ndk.sh'
VERSION = '28.2.13676358'
GOOD = '[     c] Android\n[    14] .\n[    18] r28c\n[    58] 13676358\n'


class AndroidNDKTest(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory(prefix='ndk stamp ')
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.ndk = self.root / 'ndk' / VERSION
        readelf = self.ndk / 'toolchains/llvm/prebuilt/linux-x86_64/bin/llvm-readelf'
        readelf.parent.mkdir(parents=True)
        readelf.write_text('#!/bin/sh\n[ "$*" = "-p .note.android.ident -" ] || exit 1\ncat\n')
        readelf.chmod(0o700)
        (self.ndk / 'source.properties').write_text('Pkg.Revision = ' + VERSION + '\n')

    def check(self, bad=None, stamp=None):
        paths = []
        for abi in ('arm64-v8a', 'x86_64'):
            path = self.root / (abi + '.apk')
            paths.append(path)
            with zipfile.ZipFile(path, 'w') as archive:
                for so in ('libcnativeapi.so', 'libvelum.so'):
                    name = f'lib/{abi}/{so}'
                    if (abi, so) != bad:
                        archive.writestr(name, GOOD)
                    elif stamp is not None:
                        archive.writestr(name, stamp)
        return subprocess.run(['bash', CHECK, *paths], capture_output=True, timeout=10,
                              env=dict(os.environ, ANDROID_NDK_HOME=str(self.ndk), NDK_VERSION=VERSION))

    def test_checked_both_libraries_for_each_abi(self):
        good = self.check()
        self.assertEqual(good.returncode, 0, good.stderr)
        for abi in ('arm64-v8a', 'x86_64'):
            for so in ('libcnativeapi.so', 'libvelum.so'):
                with self.subTest(abi=abi, so=so):
                    old = self.check((abi, so), GOOD.replace('13676358', '13676359'))
                    self.assertNotEqual(old.returncode, 0)
                    self.assertIn(f'lib/{abi}/{so}'.encode(), old.stderr)

    def test_missing_ambiguous_or_foreign_note(self):
        for stamp in (None, '', GOOD * 2, GOOD.replace('Android', 'Other')):
            with self.subTest(stamp=stamp):
                self.assertNotEqual(self.check(('arm64-v8a', 'libcnativeapi.so'), stamp).returncode, 0)

    def test_wrong_compiler_installation(self):
        (self.ndk / 'source.properties').write_text('Pkg.Revision = 27.3.13750724\n')
        self.assertNotEqual(self.check().returncode, 0)


if __name__ == '__main__':
    unittest.main()
