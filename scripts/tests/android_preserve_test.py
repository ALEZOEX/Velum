"""Offline checks for the disposable VelumLab upgrade scenario."""
from argparse import Namespace
import importlib.util
import json
from pathlib import Path
import tempfile
import unittest
from unittest.mock import Mock, call, patch
import zipfile


spec = importlib.util.spec_from_file_location(
    'preserve', Path(__file__).resolve().parents[1] / 'test-android-preserve.py')
upgrade = importlib.util.module_from_spec(spec)
spec.loader.exec_module(upgrade)
Failure = upgrade.LAB['Failure']


def saved():
    return {'version': 2, 'selected': 1, 'profiles': [
        dict(row, id=str(index)) for index, row in enumerate(upgrade.ROWS)]}


class UpgradeTests(unittest.TestCase):
    def setUp(self):
        self.enterContext(patch('subprocess.Popen', side_effect=AssertionError('Offline only')))
        self.args = Namespace(disposable=True, previous=Path(__file__), apk=Path(__file__))
        self.answers = {
            'id -u': b'2000', 'am get-current-user': b'0', 'getprop sys.boot_completed': b'1',
            'getprop ro.build.version.sdk': b'34', 'getprop ro.product.cpu.abi': b'x86_64',
            'pm list packages -u': b'package:android\n', 'pm list packages -3 -u': b'',
            'settings get secure always_on_vpn_app': b'null',
            'settings get secure always_on_vpn_lockdown': b'0',
        }
        self.adb = Mock(return_value=b'List of devices attached\nemulator-5560\tdevice\n')
        self.enterContext(patch.dict(upgrade.LAB, isolation=Mock(), emulator=Mock(),
                                     adb=self.adb, tunnels=list, uplinks=dict))
        self.shell = self.enterContext(patch.object(upgrade, 'shell', side_effect=self.answers.__getitem__))

    def test_refuse_before_adb_without_explicit_consent_or_isolation(self):
        self.args.disposable = False
        with self.assertRaises(Failure):
            upgrade.run(self.args)
        upgrade.LAB['isolation'].side_effect = Failure('no isolation')
        with self.assertRaisesRegex(Failure, 'isolation'):
            upgrade.guard(False)
        self.adb.assert_not_called()

    def test_only_empty_lab_without_vpn(self):
        upgrade.guard(False)
        for key, bad in [
            ('pm list packages -u', b'package:android\npackage:app.velum'),
            ('pm list packages -3 -u', b'package:other'),
            ('am get-current-user', b'10'),
            ('settings get secure always_on_vpn_app', b'other'),
            ('settings get secure always_on_vpn_lockdown', b'1'),
        ]:
            with self.subTest(key=key), patch.dict(self.answers, {key: bad}), self.assertRaises(Failure):
                upgrade.guard(False)
        for overrides in [dict(tunnels=lambda: [b'tun0']), dict(uplinks=lambda: {'VPN': '1'}),
                          dict(emulator=Mock(side_effect=Failure('wrong AVD')))]:
            with patch.dict(upgrade.LAB, overrides), self.assertRaises(Failure):
                upgrade.guard(False)
        self.adb.return_value += b'emulator-5562\tdevice\n'
        with self.assertRaises(Failure):
            upgrade.guard(False)
        self.assertTrue(all(c == call('devices') for c in self.adb.mock_calls))

    def test_package_preflight(self):
        apk = Path(self.enterContext(tempfile.TemporaryDirectory())) / 'fixture.apk'
        with zipfile.ZipFile(apk, 'w') as archive:
            for name in ('assets/flutter_assets/kernel_blob.bin', 'lib/x86_64/libvelum.so',
                         'lib/x86_64/libflutter.so'):
                archive.writestr(name, b'test')
        info = b"package: name='app.velum' versionCode='42' versionName='test'\napplication-debuggable\n"
        with patch.dict('os.environ', ANDROID_HOME='/sdk'), patch('subprocess.check_output') as dump:
            dump.return_value = info
            self.assertEqual(upgrade.version(apk), 42)
            for bad in (info.replace(b'app.velum', b'app.other'), info.splitlines()[0]):
                dump.return_value = bad
                with self.assertRaises(Failure):
                    upgrade.version(apk)

    def test_reject_reinstall_and_downgrade(self):
        for codes in [(2, 2), (2, 1)]:
            with patch.object(upgrade, 'version', side_effect=codes), self.assertRaises(Failure):
                upgrade.run(self.args)
        self.adb.assert_not_called()

    def test_install_checks_actual_version_and_never_retries(self):
        self.adb.return_value = b'Success\n'
        self.answers['pm list packages --show-versioncode app.velum'] = b'package:app.velum versionCode:1'
        with patch.object(upgrade, 'guard') as guard, self.assertRaisesRegex(Failure, 'version'):
            upgrade.install('new.apk', 2, replace=True)
        self.adb.assert_called_once_with('install', '-t', '-r', 'new.apk', timeout=120)
        self.assertEqual(guard.call_args_list, [call(installed=True)] * 2)

    def test_ambiguous_install_stops_without_cleanup(self):
        self.adb.return_value = b'Performing Streamed Install\n'
        with patch.object(upgrade, 'guard'), self.assertRaisesRegex(Failure, 'not confirmed'):
            upgrade.install('old.apk', 1, replace=False)
        self.adb.assert_called_once_with('install', '-t', '-R', 'old.apk', timeout=120)
        self.shell.assert_not_called()

    def test_detect_lost_profiles_changed_uri_selection_or_favorites(self):
        for mutate in [
            lambda state: state['profiles'].pop(),
            lambda state: state['profiles'][0].update(uri='changed'),
            lambda state: state.update(selected=0),
            lambda state: state['profiles'][0].update(favorite=False),
            lambda state: state['profiles'][1].update(favorite=True),
        ]:
            state = saved()
            mutate(state)
            self.answers['run-as app.velum cat no_backup/profiles.json'] = json.dumps(state)
            with self.assertRaises(Failure):
                upgrade.check_store()

    def test_one_seed_before_replacement_and_favorite_distinct_from_selection(self):
        self.enterContext(patch('builtins.print'))
        self.args.previous = Path(upgrade.__file__)
        self.adb.return_value = b'Success\n'
        reads = iter([b'package:app.velum versionCode:1', b'package:app.velum versionCode:2'])

        def shell(command, **kwargs):
            if command.startswith('pm list'):
                return next(reads)
            if command.startswith('run-as app.velum cat'):
                return json.dumps(saved())
            if 'data' in kwargs:
                self.assertEqual(self.adb.call_count, 1)
                self.assertEqual(json.loads(kwargs['data'])['selected'], 0)
            else:
                self.assertEqual(command, 'am start -W -n app.velum/.MainActivity')

        self.shell.side_effect = shell
        with patch.object(upgrade, 'version', side_effect=[1, 2]), patch.object(upgrade, 'guard'), \
                patch.object(upgrade, 'ui', side_effect=lambda label, *a, **kw: label) as ui, \
                patch.object(upgrade, 'tap') as tap:
            upgrade.run(self.args)
        self.assertEqual(self.adb.call_args_list, [
            call('install', '-t', '-R', str(self.args.previous.resolve()), timeout=120),
            call('install', '-t', '-r', str(self.args.apk.resolve()), timeout=120)])
        self.assertEqual(sum('data' in c.kwargs for c in self.shell.call_args_list), 1)
        self.assertEqual(tap.call_args_list, [call('Серверы'), call('VelumBackup'), call('Избранное')])
        ui.assert_called_with('VelumLab', unique=True)


if __name__ == '__main__':
    unittest.main()
