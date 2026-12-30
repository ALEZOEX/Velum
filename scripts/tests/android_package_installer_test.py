"""Offline flow checks. No filesystem APKs, Android tools or guest required."""
import hashlib
import importlib.util
import unittest
from argparse import Namespace
from itertools import product
from pathlib import Path
from unittest.mock import Mock, call, patch

spec = importlib.util.spec_from_file_location(
    'installer', Path(__file__).resolve().parents[1] / 'test-android-package-installer.py')
lab = importlib.util.module_from_spec(spec)
spec.loader.exec_module(lab)
Failure = lab.LAB['Failure']


class PackageInstallerTests(unittest.TestCase):
    def setUp(self):
        self.enterContext(patch('subprocess.Popen', side_effect=AssertionError('Offline only')))
        self.enterContext(patch('builtins.print'))
        self.args = Namespace(disposable=True, previous=Mock(), apk=Mock(), preview=9,
                              hosted=False, official=False)
        self.old = self.args.previous.resolve.return_value
        self.new = self.args.apk.resolve.return_value
        self.old.read_bytes.return_value = b'old'
        self.new.read_bytes.return_value = b'new'
        e = self.e = Mock()
        self.enterContext(patch.dict(lab.REFRESH['CHECK'], check_apk=e.check))
        self.enterContext(patch.dict(lab.SIGNED, choose=e.choose))
        self.enterContext(patch.dict(lab.SIGNED['verify_adjacent'].__globals__, release=e.release))
        self.enterContext(patch.dict(lab.PREP, guard=e.guard, system_ui=e.system, confirm=e.confirm))
        self.enterContext(patch.dict(lab.PREP['LOCK'], wait_until=self.wait))
        self.enterContext(patch.dict(lab.UPGRADE, install=e.install, guard=e.guest, launch=e.launch))
        self.enterContext(patch.dict(lab.REFRESH['SUB'], import_file=e.import_file))
        self.enterContext(patch.dict(lab.REFRESH, select_last=e.select_last))
        self.enterContext(patch.multiple(lab, ui=e.ui, tap=e.tap, shell=e.shell))
        e.ui.return_value = {'text': lab.PROMPT}
        e.ui.side_effect = self.window
        self.files_mode = b'deny'
        self.packages = b'package:com.android.documentsui uid:10072\npackage:com.android.mtp uid:10065\n'
        e.shell.side_effect = self.shell
        e.confirm.side_effect = self.confirm
        self.set_pair(9)
        self.download = b'new'

    def set_pair(self, preview):
        self.args.preview = preview
        self.version = lab.SIGNED['CANDIDATES'][preview - 1][1]
        self.target = lab.SIGNED['CANDIDATES'][preview][1]
        self.e.release.side_effect = [(self.version, b'a'), (self.target, b'a')]

    def wait(self, predicate, seconds, message):
        lab.require(predicate(), message)

    def confirm(self, button, action):
        if action == 'Update':
            self.version = self.target

    def window(self, name, *labels, **kwargs):
        if kwargs.get('package') != lab.FILES:
            return self.e.ui.return_value
        self.assertEqual(labels, ('Download', 'Files in Download'))
        self.assertEqual(kwargs, {'system': True, 'package': lab.FILES, 'unique': True, 'timeout': 45})
        self.e.pick(name)
        return {'text': name, 'resource-id': 'android:id/title'}

    def shell(self, command, **kwargs):
        if command.startswith('pm list packages --show-versioncode'):
            return f'package:app.velum versionCode:{self.version}\n'.encode()
        if command == 'pm path app.velum':
            return b'package:/data/app/~~abc==/app.velum-xyz==/base.apk\n'
        if command.startswith('sha256sum '):
            data = self.download if '/Download/' in command else (
                b'new' if self.version == self.target else b'old')
            return hashlib.sha256(data).hexdigest().encode() + b'  file\n'
        if command == 'pm list packages -U --user 0':
            return self.packages
        if command.startswith('cmd appops get com.android.documentsui '):
            result = self.files_mode
            self.files_mode = b'allow'
            return b'REQUEST_INSTALL_PACKAGES: ' + result + b'; time=1s'
        if command.startswith('am start -W -a android.intent.action.VIEW'):
            self.assertEqual(command, 'am start -W -a android.intent.action.VIEW '
                             '-n com.android.documentsui/.files.FilesActivity '
                             '-t vnd.android.document/directory '
                             '-d content://com.android.externalstorage.documents/document/primary%3ADownload')
            return b'Status: ok\n'
        if command.startswith(('am start ', 'am broadcast ', 'am force-stop ', 'input keyevent BACK',
                               'umask ', 'cat >> /sdcard/Download/', 'rm -f /sdcard/Download/')):
            return b''
        self.fail('Unexpected shell operation')

    def test_unresolved_files_does_not_drive_an_unrelated_window(self):
        for result in (b'', b'Error: Activity not started', b'Status: timeout\n',
                       b'Error: component refused\nStatus: ok\n'):
            with (self.subTest(result=result), patch.object(lab, 'shell', return_value=result),
                  self.assertRaisesRegex(Failure, 'Files launcher')):
                lab.open_candidate('synthetic.apk')
        self.e.pick.assert_not_called()
        self.e.confirm.assert_not_called()

    def test_virtual_downloads_and_unrelated_views_never_receive_taps(self):
        for resource in ('com.android.documentsui:id/summary', 'other:id/title', ''):
            tile = {'text': 'synthetic.apk', 'resource-id': resource}
            with (self.subTest(resource=resource), patch.object(lab, 'ui', return_value=tile),
                  self.assertRaisesRegex(Failure, 'file tile')):
                lab.open_candidate('synthetic.apk')
        self.e.tap.assert_not_called()

    def test_ambiguous_or_missing_files_uid_does_not_change_permissions(self):
        self.e.ui.return_value = {'text': 'SETTINGS'}
        valid = self.packages
        for rows in (b'', b'package:other.files uid:10072',
                     valid + b'package:other.files uid:10072', valid + b'Error',
                     valid + valid, valid.replace(b'10072', b'1000')):
            self.packages = rows
            with self.subTest(rows=rows), self.assertRaisesRegex(Failure, 'Files UID'):
                lab.allow_files_if_needed()
            self.assertEqual(self.files_mode, b'deny')
        self.e.tap.assert_not_called()

    def test_install_source_requires_denial_for_documentsui_before_toggle(self):
        self.e.ui.return_value = {'text': 'SETTINGS'}
        for mode in (b'default', b'allow', b'ignore', b'deny-other'):
            self.files_mode = mode
            with self.subTest(mode=mode), self.assertRaisesRegex(Failure, 'Files app-op'):
                lab.allow_files_if_needed()
        self.e.tap.assert_not_called()

    def test_preview_8_to_9_cancel_restart_retry(self):
        lab.run(self.args)
        e = self.e
        e.guard.assert_called_once_with(disposable_local=True)
        e.install.assert_called_once_with(self.old, 19007, replace=False)
        self.assertLess(e.mock_calls.index(call.guard(disposable_local=True)),
                        e.mock_calls.index(call.install(self.old, 19007, replace=False)))
        self.assertEqual(e.check.call_args_list, [
            call(path, release=True, abi='x86_64') for path in (self.old, self.new)])
        self.assertEqual(e.release.call_args_list, [
            call(self.old, '0.1.0-alpha.6-preview.8'), call(self.new, '0.1.0-alpha.6-preview.9')])
        name = e.pick.call_args.args[0]
        self.assertEqual(e.pick.call_args_list, [call(name), call(name)])
        self.assertEqual(e.system.call_args_list, [
            call(lab.INSTALLER, 'Velum', lab.PROMPT, resource=lab.INSTALLER + ':id/button2', timeout=60),
            call(lab.FILES, name, timeout=60),
            call(lab.INSTALLER, 'Velum', lab.PROMPT, resource=lab.INSTALLER + ':id/button1', timeout=60)])
        self.assertEqual([c.args[1] for c in e.confirm.call_args_list], ['Cancel', 'Update'])
        self.assertEqual([c[0] for c in e.mock_calls if c[0] in ('confirm', 'launch', 'choose', 'pick')],
                         ['pick', 'confirm', 'launch', 'choose'] * 2)
        self.assertEqual(e.launch.call_args_list, [call(lab.LAST)] * 2)
        self.assertEqual(e.select_last.call_count, 3)
        self.assertTrue(all(c.kwargs['check_count'] for c in e.choose.call_args_list))
        self.assertIn(f'rm -f /sdcard/Download/{name}', e.shell.call_args.args[0])

    def test_beta1_to_beta2_cancel_restart_retry(self):
        self.set_pair(14)
        self.args.official = True
        signer = lab.SIGNED['VELUM_SIGNER']
        self.e.release.side_effect = [(29000, signer), (34000, signer)]
        lab.run(self.args)
        self.e.install.assert_called_once_with(self.old, 29000, replace=False)
        self.assertEqual(self.e.release.call_args_list, [
            call(self.old, '0.1.0-beta.1'), call(self.new, '0.1.0-beta.2')])
        self.assertEqual([c.args[1] for c in self.e.confirm.call_args_list], ['Cancel', 'Update'])
        self.assertEqual(self.version, 34000)

    def test_preview_7_to_8_settings_for_files(self):
        self.set_pair(8)
        self.e.ui.return_value = {'text': 'Settings'}
        lab.run(self.args)
        self.assertEqual(self.version, 19007)
        self.e.system.assert_any_call('com.android.settings', 'Allow from this source', 'Files')
        self.assertEqual([c.args[1] for c in self.e.confirm.call_args_list],
                         ['Settings', 'Cancel', 'Update'])

    def test_settings_for_another_source_must_not_grant_permission(self):
        # AOSP sometimes shows "Sounds" even after tapping the APK in Files.
        # Do not toggle a permission or match on the switch label alone.
        self.e.ui.return_value = {'text': 'Settings'}
        self.e.system.side_effect = lab.PREP['LAB']['Failure']('No Files identity')
        with self.assertRaisesRegex(Failure, 'Files as the installation source'):
            lab.allow_files_if_needed()
        self.e.system.assert_called_once_with(
            'com.android.settings', 'Allow from this source', 'Files')
        self.e.tap.assert_not_called()
        self.e.shell.assert_not_called()

    def test_require_disposable_and_guard(self):
        self.args.disposable = False
        with self.assertRaises(Failure):
            lab.run(self.args)
        self.assertFalse(self.e.mock_calls)
        self.args.disposable = True
        self.e.guard.side_effect = Failure('guard')
        with self.assertRaisesRegex(Failure, 'guard'):
            lab.run(self.args)
        self.e.install.assert_not_called()
        self.e.shell.assert_not_called()

    def test_hosted_requires_official_before_guest_access(self):
        self.args.hosted = True
        with self.assertRaisesRegex(Failure, '--hosted requires --official'):
            lab.run(self.args)
        self.assertFalse(self.e.mock_calls)

    def test_official_rejects_matching_unpublished_signers(self):
        self.args.official = True
        with self.assertRaisesRegex(Failure, 'Unexpected Velum signing certificate'):
            lab.run(self.args)
        self.e.guard.assert_not_called()

    def test_official_local_and_hosted(self):
        previews = sorted(n for n in lab.SIGNED['PAIRS'] if n >= 8)
        self.assertIn(10, previews)
        for preview, hosted in product(previews, (False, True)):
            with self.subTest(preview=preview, hosted=hosted):
                flags = ['--hosted'] if hosted else []
                args = lab.installer_parser().parse_args([
                    '--disposable', '--preview', str(preview), '--previous', 'old.apk',
                    '--apk', 'new.apk', '--official', *flags])
                self.args.official, self.args.hosted = args.official, args.hosted
                self.set_pair(args.preview)
                self.e.reset_mock()
                self.e.release.side_effect = [(code, lab.SIGNED['VELUM_SIGNER'])
                                              for code in (self.version, self.target)]
                lab.run(self.args)
                self.e.guard.assert_called_once_with(disposable_local=not hosted)
                self.assertEqual(self.version, self.target)
                self.assertEqual([c.args[1] for c in self.e.confirm.call_args_list], ['Cancel', 'Update'])

    def test_unregistered_or_incompatible_preview_before_apk_or_guest_access(self):
        for preview in (0, 7, max(lab.SIGNED['PAIRS']) + 1):
            with self.subTest(preview=preview):
                with self.assertRaises(Failure):
                    lab.verified_pair(self.old, self.new, preview, official=True)
        self.assertFalse(self.e.mock_calls)

    def test_bad_pair_before_guest_access(self):
        for old, new, signer in [(19007, 19008, b'b'), (19007, 19007, b'a'), (19006, 19008, b'a')]:
            self.e.release.side_effect = [(old, b'a'), (new, signer)]
            with self.subTest(old=old, new=new, signer=signer), self.assertRaises(Failure):
                lab.run(self.args)
        self.e.guard.assert_not_called()

    def test_corrupt_copy_never_opened(self):
        self.download = b'corrupt'
        with self.assertRaisesRegex(Failure, 'digest'):
            lab.run(self.args)
        self.e.pick.assert_not_called()
        self.assertTrue(self.e.shell.call_args.args[0].startswith('rm -f /sdcard/Download/'))

    def test_early_upgrade_blocks_confirmation(self):
        self.version = self.target
        with self.assertRaisesRegex(Failure, 'before system confirmation'):
            lab.run(self.args)
        self.e.confirm.assert_not_called()

    def test_cancel_must_keep_version(self):
        self.e.confirm.side_effect = lambda *_: setattr(self, 'version', self.target)
        with self.assertRaisesRegex(Failure, 'Unexpected installed version'):
            lab.run(self.args)
        self.e.confirm.assert_called_once()

    def test_no_retry_after_profile_loss(self):
        self.e.launch.side_effect = Failure('selection missing')
        with self.assertRaisesRegex(Failure, 'selection missing'):
            lab.run(self.args)
        self.e.confirm.assert_called_once()

    def test_consent_alone_does_not_pass(self):
        self.e.confirm.side_effect = None
        with self.assertRaisesRegex(Failure, 'System update not installed'):
            lab.run(self.args)
        self.e.launch.assert_called_once()


if __name__ == '__main__':
    unittest.main()
