"""Offline responses only. Never invoke the Android tools."""
from contextlib import redirect_stdout
import io
from pathlib import Path
import runpy
import subprocess
import sys
import unittest
from unittest.mock import patch

DEVICE = runpy.run_path(str(Path(__file__).resolve().parents[1] / 'verify-android-device.py'))
MAIN = DEVICE['main']
OLD, NEW = 'a' * 64, 'b' * 64
BASE = '/data/app/~~private=/app.velum-private=/base.apk'
PATH = 'pm path --user 0 app.velum'
VERSION = 'pm list packages --user 0 --show-versioncode app.velum'
SIGNER = b'Signer #1 certificate SHA-256 digest: ' + b'c' * 64
INFO = (b"package: name='app.velum' versionCode='17007' versionName='0.1.0-alpha.6-preview.8'\n"
        b"native-code: 'arm64-v8a'")


class DeviceTest(unittest.TestCase):
    def setUp(self):
        self.commands = []
        self.previous_signer = self.signer = SIGNER
        self.previous_info = INFO.replace(b'17007', b'17006').replace(b'preview.8', b'preview.7')
        self.info = INFO
        self.answers = {
            'getprop ro.product.cpu.abi': 'arm64-v8a',
            'getprop ro.kernel.qemu': '',
            'getprop ro.boot.qemu': '0',
            'getprop ro.build.type': 'user',
            'getprop ro.debuggable': '0',
            'am get-current-user': '0',
            VERSION: 'package:app.velum versionCode:17007',
            PATH: 'package:' + BASE,
            'sha256sum ' + BASE: NEW + '  ' + BASE,
        }
        self.argv = ['verify', 'after', '--previous', 'old.apk', '--apk', 'new.apk',
                     '--sha256', NEW, '--preview', '8', '--code', '17007']

    def respond(self, argv, **kwargs):
        self.assertEqual(kwargs, dict(stdin=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=60))
        if argv[0] == 'adb':
            self.assertEqual(argv[:3], ('adb', '-d', 'shell'))
            self.commands.append(argv[3])
            self.assertIn(argv[3], self.answers)
            return self.answers[argv[3]].encode() + b'\r\n'
        old = argv[-1].name == 'old.apk'
        if argv[0].name == 'apksigner':
            self.assertEqual(argv[1:3], ('verify', '--print-certs'))
            return self.previous_signer if old else self.signer
        self.assertEqual(argv[0].name, 'aapt')
        return self.previous_info if old else self.info

    def execute(self, failure=None):
        def digest(apk):
            return OLD if apk.name == 'old.apk' else NEW

        with patch.object(sys, 'argv', self.argv), patch.dict('os.environ', ANDROID_HOME='sdk'), \
                patch.dict(MAIN.__globals__, digest=digest), \
                patch.dict(DEVICE['CHECK'], check_apk=lambda apk, release, abi: self.assertEqual(
                    (release, abi), (True, 'arm64-v8a'))), \
                patch.object(subprocess, 'check_output', side_effect=failure or self.respond), \
                redirect_stdout(io.StringIO()) as out:
            MAIN()
            return out.getvalue()

    def test_before_and_after(self):
        after = self.execute()
        self.assertIn('after OK arm64-v8a preview.8 17006 -> 17007 signer=match', after)
        self.assertNotIn('private', after)
        self.assertEqual(self.commands.count(PATH), 2)
        self.argv[1] = 'before'
        self.answers[VERSION] = 'package:app.velum versionCode:17006'
        self.answers['sha256sum ' + BASE] = OLD + '  ' + BASE
        self.assertEqual(self.execute(), after.replace('after', 'before'))

    def official_pair(self):
        self.argv[9:] = ['9', '--code', '17008', '--official']
        self.previous_info = INFO
        self.info = INFO.replace(b'17007', b'17008').replace(b'preview.8', b'preview.9')
        self.previous_signer = self.signer = SIGNER.replace(b'c' * 64, DEVICE['PREVIEWS']['VELUM_SIGNER'])
        self.answers[VERSION] = 'package:app.velum versionCode:17008'

    def test_beta_requires_registered_preview12_and_pinned_certificate_even_without_official(self):
        self.official_pair()
        self.argv[1] = 'files'
        self.argv[9:] = ['13', '--code', '27000']
        self.previous_info = INFO.replace(b'17007', b'17013').replace(b'preview.8', b'preview.12')
        self.info = INFO.replace(b'17007', b'27000').replace(b'alpha.6-preview.8', b'beta.1')
        self.assertIn('files OK arm64-v8a beta.1 17013 -> 27000', self.execute())
        self.previous_info = INFO
        with self.assertRaisesRegex(SystemExit, 'registered ARM64'):
            self.execute()
        self.previous_signer = self.signer = SIGNER
        with self.assertRaisesRegex(SystemExit, 'Unexpected Velum signing certificate'):
            self.execute()
        self.assertFalse(self.commands)

    def test_beta2_requires_adjacent_beta1_and_pinned_certificate_without_official(self):
        self.official_pair()
        self.argv[1] = 'files'
        self.argv[9:] = ['14', '--code', '32000']
        self.previous_info = INFO.replace(b'17007', b'27000').replace(b'alpha.6-preview.8', b'beta.1')
        self.info = INFO.replace(b'17007', b'32000').replace(b'alpha.6-preview.8', b'beta.2')
        self.assertIn('files OK arm64-v8a beta.2 27000 -> 32000', self.execute())
        with patch.object(self, 'previous_info', INFO.replace(b'17007', b'17013').replace(
                b'preview.8', b'preview.12')), self.assertRaisesRegex(SystemExit, 'registered ARM64'):
            self.execute()
        self.previous_signer = self.signer = SIGNER
        with self.assertRaisesRegex(SystemExit, 'Unexpected Velum signing certificate'):
            self.execute()
        self.assertFalse(self.commands)

    def test_official_upgrade(self):
        self.official_pair()
        self.assertIn('after OK arm64-v8a preview.9 17007 -> 17008', self.execute())
        self.assertEqual(len(self.commands), 10)

    def test_artifacts_only_does_not_read_phone_or_claim_installation(self):
        self.official_pair()
        self.argv[1] = 'files'
        output = self.execute()
        self.assertIn('files OK arm64-v8a preview.9 17007 -> 17008', output)
        self.assertIn('Device installation and traffic UNVERIFIED', output)
        self.assertNotIn('after OK', output)
        self.previous_signer = self.signer = SIGNER
        with self.assertRaisesRegex(SystemExit, 'Unexpected Velum signing certificate'):
            self.execute()
        self.assertFalse(self.commands)

    def test_official_rejections_before_adb(self):
        self.official_pair()
        self.previous_signer = self.signer = SIGNER
        with self.assertRaisesRegex(SystemExit, 'Unexpected Velum signing certificate'):
            self.execute()
        self.official_pair()
        self.previous_info = INFO.replace(b'17007', b'17006')
        with self.assertRaisesRegex(SystemExit, 'registered ARM64'):
            self.execute()
        self.official_pair()
        self.argv[-2] = '17009'
        self.info = self.info.replace(b'17008', b'17009')
        with self.assertRaisesRegex(SystemExit, 'registered ARM64'):
            self.execute()
        self.assertFalse(self.commands)

    def test_local_rejections_before_adb(self):
        for self.signer in (b'', SIGNER.replace(b'c' * 64, b'd' * 64),
                            SIGNER + b'\n' + SIGNER.replace(b'#1', b'#2')):
            with self.assertRaises(SystemExit):
                self.execute()
        self.signer = SIGNER
        for self.info in (INFO.replace(b'app.velum', b'app.velum.test'), INFO + b'\napplication-debuggable',
                          INFO.replace(b'arm64-v8a', b'x86_64'), INFO.replace(b'17007', b'17006'),
                          INFO.replace(b'preview.8', b'preview.9')):
            with self.assertRaises(SystemExit):
                self.execute()
        self.info = INFO
        self.argv[-1] = '17006'
        self.info = INFO.replace(b'17007', b'17006')
        with self.assertRaisesRegex(SystemExit, 'Unexpected preview or version codes'):
            self.execute()
        self.info = INFO
        self.argv[-1] = '17007'
        self.argv[7] = OLD
        with self.assertRaisesRegex(SystemExit, 'Candidate APK digest mismatch'):
            self.execute()
        self.assertFalse(self.commands)

    def test_wrong_device_or_package(self):
        for command, value in [('getprop ro.kernel.qemu', '1'), ('getprop ro.boot.qemu', '1'),
                               ('getprop ro.product.cpu.abi', 'x86_64'), ('am get-current-user', '10'),
                               ('getprop ro.debuggable', '1'), (VERSION, 'package:app.velum versionCode:17006'),
                               ('sha256sum ' + BASE, OLD + '  ' + BASE),
                               (PATH, 'package:' + BASE + '\npackage:split.apk'),
                               (PATH, 'package:' + BASE + '; echo private')]:
            with self.subTest(command=command), patch.dict(self.answers, {command: value}):
                with self.assertRaises(SystemExit) as error:
                    self.execute()
                self.assertNotIn('private', str(error.exception))

    def test_replacement_during_device_hash(self):
        def replacement(argv, **kwargs):
            result = self.respond(argv, **kwargs)
            if argv[-1] == "sha256sum " + BASE:
                self.answers[PATH] = "package:" + BASE.replace("private", "other")
            return result

        with self.assertRaisesRegex(SystemExit, "Package changed"):
            self.execute(replacement)

    def test_no_diagnostics_from_tool_or_parser(self):
        with self.assertRaises(SystemExit) as error:
            self.execute(subprocess.CalledProcessError(1, ['secret'], stderr=b'private'))
        self.assertNotIn('secret', str(error.exception))
        self.assertNotIn('private', str(error.exception))
        self.argv[1] = 'secret'
        with patch.object(sys, 'stderr', io.StringIO()) as err, self.assertRaises(SystemExit):
            self.execute()
        self.assertNotIn('secret', err.getvalue())


if __name__ == '__main__':
    unittest.main()
