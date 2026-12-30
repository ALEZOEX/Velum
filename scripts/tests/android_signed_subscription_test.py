"""Offline checks for the signed Android Xray file upgrade."""
from argparse import Namespace
import importlib.util
import json
from pathlib import Path
import subprocess
import tempfile
import unittest
from unittest.mock import Mock, call, patch
import zipfile


spec = importlib.util.spec_from_file_location(
    'signed', Path(__file__).resolve().parents[1] / 'test-android-signed-subscription.py')
signed = importlib.util.module_from_spec(spec)
spec.loader.exec_module(signed)
Failure = signed.LAB['Failure']
CERT = b'Signer #1 certificate SHA-256 digest: ' + b'ab' * 32 + b'\n'


class SignedSubscriptionTests(unittest.TestCase):
    def setUp(self):
        self.enterContext(patch('subprocess.Popen', side_effect=AssertionError('Offline only')))
        self.enterContext(patch.dict('os.environ', ANDROID_HOME='/sdk'))
        self.enterContext(patch('builtins.print'))
        root = Path(self.enterContext(tempfile.TemporaryDirectory()))
        self.args = Namespace(disposable=True, preview=False, previous=root / 'old.apk', apk=root / 'new.apk')
        for path in (self.args.previous, self.args.apk):
            with zipfile.ZipFile(path, 'w') as archive:
                for name in ('libapp.so', 'libflutter.so', 'libvelum.so'):
                    archive.writestr('lib/x86_64/' + name, b'fixture')
        self.old = (b"package: name='app.velum' versionCode='14000' versionName='0.1.0-alpha.5'\n"
                    b"native-code: 'x86_64'\n")
        self.new = self.old.replace(b'14000', b'24000').replace(b'alpha.5', b'alpha.6')
        self.tools = self.enterContext(patch('subprocess.check_output',
                                             side_effect=[self.old, CERT, self.new, CERT]))
        self.shell = self.enterContext(patch.object(signed, 'shell'))

    def test_preview_cli_pins_exact_candidate(self):
        parser = signed.signed_parser('test')
        base = ['--disposable', '--previous', str(self.args.previous), '--apk', str(self.args.apk)]
        candidates = [
            ([], self.new, 24000),
            (['--preview'], self.new.replace(b'alpha.6', b'alpha.6-preview.1').replace(b'24000', b'19000'), 19000),
            (['--preview', '2'], self.new.replace(b'alpha.6', b'alpha.6-preview.2').replace(b'24000', b'19001'), 19001),
            (['--preview', '3'], self.new.replace(b'alpha.6', b'alpha.6-preview.3').replace(b'24000', b'19002'), 19002),
            (['--preview', '4'], self.new.replace(b'alpha.6', b'alpha.6-preview.4').replace(b'24000', b'19003'), 19003),
            (['--preview', '5'], self.new.replace(b'alpha.6', b'alpha.6-preview.5').replace(b'24000', b'19004'), 19004),
            (['--preview', '6'], self.new.replace(b'alpha.6', b'alpha.6-preview.6').replace(b'24000', b'19005'), 19005),
            (['--preview', '7'], self.new.replace(b'alpha.6', b'alpha.6-preview.7').replace(b'24000', b'19006'), 19006),
            (['--preview', '8'], self.new.replace(b'alpha.6', b'alpha.6-preview.8').replace(b'24000', b'19007'), 19007),
            (['--preview', '9'], self.new.replace(b'alpha.6', b'alpha.6-preview.9').replace(b'24000', b'19008'), 19008),
        ]
        for flags, _, expected in candidates:
            args = parser.parse_args(base + flags)
            for _, info, version in candidates:
                for _, _, code in candidates:
                    candidate = info.replace(str(version).encode(), str(code).encode())
                    self.tools.side_effect = [self.old, CERT, candidate, CERT]
                    with self.subTest(flags=flags, version=version, code=code):
                        if expected == version == code:
                            self.assertEqual(signed.verify_pair(args.previous, args.apk, args.preview), (14000, code))
                        else:
                            with self.assertRaises(Failure):
                                signed.verify_pair(args.previous, args.apk, args.preview)

    def test_beta_accepts_official_alpha5_and_preview12_only_with_velum_signer(self):
        args = signed.signed_parser('test').parse_args([
            '--disposable', '--previous', str(self.args.previous), '--apk', str(self.args.apk),
            '--preview', '13'])
        beta = self.new.replace(b'alpha.6', b'beta.1').replace(b'24000', b'29000')
        previous = self.new.replace(b'alpha.6', b'alpha.6-preview.12').replace(b'24000', b'19013')
        official = CERT.replace(b'ab' * 32, signed.VELUM_SIGNER)
        for old, code in [(self.old, 14000), (previous, 19013)]:
            check = signed.verify_pair if code == 14000 else signed.verify_adjacent
            kwargs = {} if code == 14000 else {'official': False}
            self.tools.side_effect = [old, official, beta, official]
            self.assertEqual(check(args.previous, args.apk, args.preview, **kwargs), (code, 29000))
            self.tools.side_effect = [old, CERT, beta, CERT]
            with self.assertRaisesRegex(Failure, 'Unexpected Velum signing certificate'):
                check(args.previous, args.apk, args.preview, **kwargs)

    def test_beta2_pins_signer_and_requires_beta1_for_adjacent_updates(self):
        args = signed.signed_parser('test').parse_args([
            '--disposable', '--previous', str(self.args.previous), '--apk', str(self.args.apk),
            '--preview', '14'])
        beta1 = self.new.replace(b'alpha.6', b'beta.1').replace(b'24000', b'29000')
        beta2 = self.new.replace(b'alpha.6', b'beta.2').replace(b'24000', b'34000')
        official = CERT.replace(b'ab' * 32, signed.VELUM_SIGNER)
        for old, code in [(self.old, 14000), (beta1, 29000)]:
            check = signed.verify_pair if code == 14000 else signed.verify_adjacent
            kwargs = {} if code == 14000 else {'official': False}
            self.tools.side_effect = [old, official, beta2, official]
            self.assertEqual(check(args.previous, args.apk, args.preview, **kwargs), (code, 34000))
            self.tools.side_effect = [old, CERT, beta2, CERT]
            with self.assertRaisesRegex(Failure, 'Unexpected Velum signing certificate'):
                check(args.previous, args.apk, args.preview, **kwargs)
        preview12 = self.new.replace(b'alpha.6', b'alpha.6-preview.12').replace(b'24000', b'19013')
        self.tools.side_effect = [preview12, official, beta2, official]
        with self.assertRaises(Failure):
            signed.verify_adjacent(args.previous, args.apk, args.preview, official=True)

    def test_rejects_invalid_preview_options(self):
        parser = signed.signed_parser('test')
        base = ['--disposable', '--previous', 'old.apk', '--apk', 'new.apk']
        unregistered = str(max(signed.CANDIDATES) + 1)
        for flags in (['--prev'], ['--preview', '0'], ['--preview', '1'], ['--preview', unregistered], ['--preview', '04'],
                      ['--preview', '4', '--preview', '3'], ['--preview', '03'],
                      ['--preview', '02'], ['--preview', '--preview', '2'], ['--preview', '2', '--preview']):
            with self.subTest(flags=flags), patch('sys.stderr'), self.assertRaises(SystemExit) as error:
                parser.parse_args(base + flags)
            self.assertEqual(error.exception.code, 2)

    def test_requires_disposable_before_any_command(self):
        self.args.disposable = False
        with self.assertRaises(Failure):
            signed.run(self.args)
        self.tools.assert_not_called()
        self.shell.assert_not_called()

    def test_requires_isolation_before_adb(self):
        with patch.dict(signed.LAB, isolation=Mock(side_effect=Failure('no isolation')), adb=Mock()):
            with self.assertRaisesRegex(Failure, 'no isolation'):
                signed.run(self.args)
            signed.LAB['adb'].assert_not_called()
        self.shell.assert_not_called()

    def test_preview_requires_explicit_flag_version_and_monotonic_code(self):
        preview = self.new.replace(b'alpha.6', b'alpha.6-preview.1').replace(b'24000', b'19000')
        with patch.dict(signed.UPGRADE, install=Mock(side_effect=Failure('install reached'))) as env:
            for enabled, info in [(False, preview), (True, self.new),
                                  (True, preview.replace(b'19000', b'24000'))]:
                self.args.preview = enabled
                self.tools.side_effect = [self.old, CERT, info, CERT]
                with self.subTest(enabled=enabled, info=info), self.assertRaises(Failure):
                    signed.run(self.args)
                env['install'].assert_not_called()
            self.tools.side_effect = [self.old, CERT, preview, CERT]
            with self.assertRaisesRegex(Failure, 'install reached'):
                signed.run(self.args)
            env['install'].assert_called_once_with(self.args.previous, 14000, replace=False)

    def test_reject_invalid_pair_before_installation(self):
        install = Mock()
        with patch.dict(signed.UPGRADE, install=install):
            for bad in [
                [self.old + b'application-debuggable\n'],
                [self.old.replace(b'app.velum', b'app.other')],
                [self.old.replace(b'x86_64', b'arm64-v8a')],
                [self.new],
                [self.old.replace(b'14000', b'13999'), CERT, self.new, CERT],
                [self.old, CERT, self.new.replace(b'24000', b'24001'), CERT],
                [self.old, CERT, self.new.replace(b'24000', b'14000'), CERT],
                [self.old, CERT, self.new.replace(b'24000', b'13000'), CERT],
                [self.old, CERT, self.new, CERT.replace(b'ab', b'cd')],
                [self.old, CERT, self.new, CERT + CERT.replace(b'#1', b'#2')],
                [self.old, CERT, self.new, b''],
            ]:
                self.tools.side_effect = bad
                with self.subTest(bad=bad), self.assertRaises(Failure):
                    signed.run(self.args)
            self.tools.side_effect = [self.old, CERT, self.new, subprocess.CalledProcessError(1, 'verify')]
            with self.assertRaises(subprocess.CalledProcessError):
                signed.run(self.args)
            with zipfile.ZipFile(self.args.previous, 'a') as archive:
                archive.writestr('assets/flutter_assets/kernel_blob.bin', b'debug')
            self.tools.side_effect = [self.old]
            with self.assertRaises(Failure):
                signed.run(self.args)
        install.assert_not_called()
        self.shell.assert_not_called()

    def test_picker_failure_cleans_only_generated_file(self):
        guard = Mock()
        with patch.dict(signed.SUB, pick_file=Mock(side_effect=Failure('picker'))), \
                patch.dict(signed.UPGRADE, guard=guard), patch.object(signed, 'tap'), \
                patch.object(signed, 'ui'), self.assertRaisesRegex(Failure, 'picker'):
            signed.import_previous()
        guard.assert_called_once_with(installed=True)
        create = self.shell.call_args_list[0].args[0]
        self.assertIn('set -C', create)
        path = create.split()[-1]
        self.assertRegex(path, r'^/sdcard/Download/vl-[0-9a-f]{12}\.txt$')
        self.shell.assert_called_with(f'rm -f {path} && test ! -e {path}')

    def test_picker_then_upgrade_then_sni_selection_and_restart(self):
        events = Mock()
        events.attach_mock(self.shell, 'shell')
        picker = Mock()
        with patch.dict(signed.UPGRADE, install=events.install, launch=events.launch, guard=events.guard), \
                patch.dict(signed.SUB, pick_file=picker), patch.dict(signed.LAB, control_center=lambda _: (80, 320)), \
                patch.object(signed, 'tap', events.tap), patch.object(signed, 'ui', events.ui), \
                patch.object(signed, 'control', events.control):
            signed.run(self.args)
        self.assertEqual([c.args[0][1:3] for c in self.tools.call_args_list],
                         [['dump', 'badging'], ['verify', '--print-certs']] * 2)
        picker.assert_called_once()
        data, = [c.kwargs['data'] for c in self.shell.call_args_list if 'data' in c.kwargs]
        self.assertEqual(len(json.loads(data)), 188)
        self.assertFalse(any('run-as' in c.args[0] for c in self.shell.call_args_list))
        timeline = iter(events.mock_calls)
        for expected in [
            call.install(self.args.previous, 14000, replace=False),
            call.shell('cat >> /sdcard/Download/' + picker.call_args.args[0], data=data),
            call.ui('North001', 'Подключить VPN', unique=True, timeout=60),
            call.shell('input text North187 && input keyevent ENTER'),
            call.control('North187', 'SNI · front187.invalid', 'VLESS · TCP · REALITY'),
            call.ui('North187', 'Подключить VPN', unique=True),
            call.install(self.args.apk, 24000, replace=True),
            call.launch('North187'),
            call.shell('input text front188.invalid && input keyevent ENTER'),
            call.ui('Профилей 1 из 188'),
            call.control('South188', 'SNI · front188.invalid', 'VLESS · XHTTP · TLS'),
            call.ui('South188', 'Подключить VPN', unique=True),
            call.guard(installed=True),
            call.shell('am force-stop app.velum'),
            call.launch('South188'),
            call.guard(installed=True),
        ]:
            self.assertIn(expected, timeline)


if __name__ == '__main__':
    unittest.main()
