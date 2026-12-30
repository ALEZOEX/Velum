"""Offline regression checks for the disposable PackageInstaller lab."""
from argparse import Namespace
import hashlib
import importlib.util
import json
from pathlib import Path
import shlex
import tempfile
import unittest
from unittest.mock import Mock, call, patch


spec = importlib.util.spec_from_file_location(
    'update', Path(__file__).resolve().parents[1] / 'test-android-signed-app-update.py')
lab = importlib.util.module_from_spec(spec)
spec.loader.exec_module(lab)
Failure = lab.LAB['Failure']
SIGNER = lab.SIGNED['VELUM_SIGNER']
APK = b'PK\x03\x04offline-candidate'
HASH = hashlib.sha256(APK).hexdigest()
PATH = b'package:/data/app/~~abc==/app.velum-xyz==/base.apk\n'


class AppUpdateTests(unittest.TestCase):
    def setUp(self):
        self.enterContext(patch('subprocess.Popen', side_effect=AssertionError('Offline only')))
        self.enterContext(patch('builtins.print'))
        root = Path(self.enterContext(tempfile.TemporaryDirectory())).resolve()
        self.enterContext(patch.dict('os.environ', TMPDIR=str(root)))
        self.args = Namespace(disposable=True, from_preview=5, to_preview=0,
                              previous=root / 'old.apk', apk=root / 'new.apk')
        self.args.previous.write_bytes(b'old')
        self.args.apk.write_bytes(APK)
        e = self.e = Mock()
        e.release.side_effect = [(19004, SIGNER), (24000, SIGNER)]
        self.enterContext(patch.dict(lab.REFRESH['CHECK'], check_apk=e.check))
        self.enterContext(patch.dict(lab.SIGNED, release=e.release, choose=e.choose))
        self.enterContext(patch.dict(lab.PREP, guard=e.guard, local_avd=e.avd,
                                     system_ui=e.system, confirm=e.confirm))
        self.enterContext(patch.dict(lab.PREP['PEER'], isolation=e.isolation))
        self.enterContext(patch.dict(lab.UPGRADE, install=e.install, guard=e.guest, launch=e.launch))
        self.enterContext(patch.dict(lab.REFRESH['SUB'], import_file=e.import_file))
        self.enterContext(patch.dict(lab.REFRESH, select_last=e.select_last))
        self.enterContext(patch.dict(lab.LAB, control_center=lambda node: (300, 900)))
        self.enterContext(patch.multiple(lab, ui=e.ui, tap=e.tap, shell=e.shell))
        e.ui.return_value = {'text': lab.TITLE}
        e.shell.side_effect = self.guest_shell
        self.version = 19004
        self.path = PATH
        self.digest = HASH
        e.confirm.side_effect = self.confirm

    def confirm(self, button, action):
        if action == 'Update':
            self.version = 24000

    def guest_shell(self, command, **kwargs):
        if command.startswith('su 0 '):
            return hashlib.sha256(kwargs['data']).hexdigest().encode() + b'  candidate.apk\n'
        if command.startswith('pm list packages --show-versioncode'):
            return f'package:app.velum versionCode:{self.version}\n'.encode()
        if command == 'getprop ro.debuggable':
            return b'1'
        if command.startswith('cmd appops get'):
            return b'REQUEST_INSTALL_PACKAGES: allow; time=1s'
        if command == 'pm path app.velum':
            return self.path
        if command.startswith('sha256sum '):
            return self.digest.encode() + b'  base.apk\n'
        if command.startswith(('am start ', 'am force-stop ', 'pidof ', 'input keyevent BACK')):
            return b''
        self.fail('Unexpected shell operation')

    def test_only_old_apk_installed_by_adb_then_real_permission_cancel_and_update(self):
        lab.run(self.args)
        e = self.e
        e.guard.assert_called_once_with(disposable_local=True)
        e.install.assert_called_once_with(self.args.previous, 19004, replace=False)
        self.assertLess(e.mock_calls.index(call.guard(disposable_local=True)),
                        e.mock_calls.index(call.install(self.args.previous, 19004, replace=False)))
        self.assertEqual(e.release.call_args_list, [
            call(self.args.previous, '0.1.0-alpha.6-preview.5'),
            call(self.args.apk, '0.1.0-alpha.6')])
        self.assertEqual(e.system.call_args_list, [
            call('com.android.settings', 'Allow from this source', 'Velum'),
            call('com.android.packageinstaller', 'Velum', 'Do you want to update this app?',
                 resource='com.android.packageinstaller:id/button2', timeout=60),
            call('com.android.packageinstaller', 'Velum', 'Do you want to update this app?',
                 resource='com.android.packageinstaller:id/button1', timeout=60)])
        self.assertEqual(e.confirm.call_args_list, [
            call(e.system.return_value, 'Cancel'), call(e.system.return_value, 'Update')])
        rejected = call('Файл обновления не прошёл проверку', timeout=60)
        self.assertEqual(e.ui.call_args_list.count(rejected), 2)
        e.launch.assert_called_with(lab.LAST)
        e.choose.assert_called_once_with(lab.LAST, 'Group001%stcp.invalid', lab.FIRST,
                                         'tcp.invalid', 'VLESS · TCP · REALITY', check_count=True)
        writes = [c for c in e.shell.call_args_list if c.args[0].startswith('su ')]
        self.assertEqual(len(writes), 3)
        self.assertEqual(writes[1].kwargs['data'], b'old')
        self.assertEqual(writes[2].kwargs['data'], APK)
        self.assertNotEqual(writes[0].kwargs['data'], APK)
        self.assertEqual(len(writes[0].kwargs['data']), len(APK))
        for write, expected in zip(writes, [APK, b'old', APK], strict=True):
            command = shlex.split(write.args[0])
            self.assertEqual(command[:4], ['su', '0', 'sh', '-c'])
            self.assertIn('cd /data/user/0/app.velum', command[4])
            self.assertIn('cd velum-updates', command[4])
            metadata = next(s for s in command[4].splitlines() if s.startswith('printf '))
            self.assertEqual(json.loads(shlex.split(metadata)[2]), {
                'version': '0.1.0-alpha.6', 'size': len(expected),
                'sha256': hashlib.sha256(expected).hexdigest(), 'abi': 'x86_64'})

    def test_adjacent_private_preview_uses_registered_metadata_and_installed_code(self):
        self.args.from_preview = 11
        self.args.to_preview = 12
        self.version = 19010
        self.e.release.side_effect = [(19010, SIGNER), (19011, SIGNER)]
        self.e.confirm.side_effect = lambda _, action: setattr(
            self, 'version', 19011 if action == 'Update' else 19010)
        with patch.dict(lab.CANDIDATES, {12: ('0.1.0-alpha.6-preview.12', 19011)}):
            lab.run(self.args)
        self.e.install.assert_called_once_with(self.args.previous, 19010, replace=False)
        self.assertEqual(self.e.release.call_args_list, [
            call(self.args.previous, '0.1.0-alpha.6-preview.11'),
            call(self.args.apk, '0.1.0-alpha.6-preview.12')])
        writes = [c for c in self.e.shell.call_args_list if c.args[0].startswith('su ')]
        self.assertEqual(len(writes), 3)
        for write in writes:
            self.assertIn('"version": "0.1.0-alpha.6-preview.12"', write.args[0])

    def test_preview12_to_beta_uses_registered_metadata_and_installed_code(self):
        self.check_beta_upgrade(12, '0.1.0-alpha.6-preview.12', 19013, '0.1.0-beta.1', 29000)

    def test_beta1_to_beta2_uses_registered_metadata_and_installed_code(self):
        self.check_beta_upgrade(13, '0.1.0-beta.1', 29000, '0.1.0-beta.2', 34000)

    def check_beta_upgrade(self, source, old_name, old_code, new_name, new_code):
        self.args.from_preview = source
        self.args.to_preview = source + 1
        self.version = old_code
        self.e.release.side_effect = [(old_code, SIGNER), (new_code, SIGNER)]
        self.e.confirm.side_effect = lambda _, action: setattr(
            self, 'version', new_code if action == 'Update' else old_code)
        lab.run(self.args)
        self.e.install.assert_called_once_with(self.args.previous, old_code, replace=False)
        self.assertEqual(self.e.release.call_args_list, [
            call(self.args.previous, old_name), call(self.args.apk, new_name)])
        writes = [c for c in self.e.shell.call_args_list if c.args[0].startswith('su ')]
        self.assertEqual(len(writes), 3)
        for write in writes:
            self.assertIn(f'"version": "{new_name}"', write.args[0])

    def test_invalid_registration_or_skipped_preview_fails_before_lab(self):
        for source, target in [(11, 13), (12, 14), (13, 0), (14, 0), (14, 13), (4, 5), (5, 7), (10, 11),
                               (11, 9999), (9999, 0), (10, 10), (11, 10)]:
            self.args.from_preview, self.args.to_preview = source, target
            with self.subTest(source=source, target=target), self.assertRaises(Failure):
                lab.run(self.args)
            self.assertFalse(self.e.mock_calls)

    def test_disposable_required(self):
        self.args.disposable = False
        with self.assertRaises(Failure):
            lab.run(self.args)
        self.assertFalse(self.e.mock_calls)

    def test_untrusted_or_unexpected_pair_rejected_before_lab(self):
        for old, new, key in [(19003, 24000, SIGNER), (19004, 19005, SIGNER),
                              (19004, 24000, b'b' * 64)]:
            self.e.release.side_effect = [(old, SIGNER), (new, key)]
            with self.subTest(old=old, new=new, key=key), self.assertRaises(Failure):
                lab.run(self.args)
            self.e.guard.assert_not_called()
            self.e.install.assert_not_called()

    def test_matching_foreign_signers_rejected_before_lab(self):
        foreign = b'a' * 64
        self.e.release.side_effect = [(19004, foreign), (24000, foreign)]
        with self.assertRaisesRegex(Failure, 'Unexpected Velum signing certificate'):
            lab.run(self.args)
        self.e.guard.assert_not_called()
        self.e.install.assert_not_called()
        self.e.shell.assert_not_called()

    def test_guard_failure_prevents_privileged_guest_commands(self):
        for guard in (self.e.guard, self.e.isolation, self.e.avd, self.e.guest):
            guard.side_effect = Failure('guard')
            self.e.release.side_effect = [(19004, SIGNER), (24000, SIGNER)]
            with self.subTest(guard=guard), self.assertRaisesRegex(Failure, 'guard'):
                lab.run(self.args)
            self.assertFalse(any(c.args[0].startswith('su ') for c in self.e.shell.call_args_list))
            guard.side_effect = None

    def test_early_update_fails_on_cancel(self):
        self.e.confirm.side_effect = lambda *_: setattr(self, 'version', 24000)
        with self.assertRaisesRegex(Failure, 'Cancellation'):
            lab.run(self.args)
        self.e.confirm.assert_called_once()

    def test_update_without_user_consent_fails_before_confirmation(self):
        self.version = 24000
        with self.assertRaisesRegex(Failure, 'before system confirmation'):
            lab.system_update(19004, cancel=False)
        self.e.confirm.assert_not_called()

    def test_silent_failure_after_confirmation_does_not_pass(self):
        self.e.confirm.side_effect = None

        def immediate(predicate, seconds, message):
            lab.require(predicate(), message)

        with patch.dict(lab.PREP['LOCK'], wait_until=immediate), self.assertRaisesRegex(
                Failure, 'System update not installed'):
            lab.run(self.args)
        self.e.choose.assert_not_called()

    def test_wrong_bytes_or_unexpected_package_path_fail(self):
        self.version = 24000
        self.digest = '0' * 64
        with self.assertRaisesRegex(Failure, 'digest'):
            lab.check_installed_apk(HASH, 24000)
        self.path = PATH + b'package:/other.apk\n'
        with self.assertRaisesRegex(Failure, 'base APK'):
            lab.check_installed_apk(HASH, 24000)


if __name__ == '__main__':
    unittest.main()
