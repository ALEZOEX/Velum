"""Offline regression checks for the disposable routing file probe."""
from argparse import Namespace
import importlib.util
import json
from pathlib import Path
from tempfile import TemporaryDirectory
import unittest
from unittest.mock import Mock, call, patch


spec = importlib.util.spec_from_file_location(
    'routing_file', Path(__file__).resolve().parents[1] / 'test-android-routing-file.py')
lab = importlib.util.module_from_spec(spec)
spec.loader.exec_module(lab)
Failure = lab.LAB['Failure']


class RoutingFileTests(unittest.TestCase):
    def setUp(self):
        self.enterContext(patch('subprocess.Popen', side_effect=AssertionError('Offline only')))
        self.enterContext(patch('builtins.print'))
        root = Path(self.enterContext(TemporaryDirectory()))
        self.args = Namespace(disposable=True, apk=Path(__file__), catalog=root)
        self.example = lab.EXAMPLE.read_bytes()
        self.profile = json.loads(self.example)
        self.assertEqual(self.profile.pop('format'), 'velum-routing')
        self.settings = dict(routeProfile='Основной', routeMode='global', rules=[],
                             routeProfiles=[self.profile], routeFeeds={})
        self.install, self.guard, self.pick = Mock(), Mock(), Mock()
        self.files = {str(n): str(n).encode() for n in range(45)}
        self.enterContext(patch.dict(lab.CATALOG, TOTAL=len(self.files)))
        self.fixtures = Mock(return_value=self.files)
        self.control = Mock(return_value='profile card')
        self.geo_import, self.check_geo = Mock(), Mock()
        self.enterContext(patch.dict(lab.UPGRADE, install=self.install, guard=self.guard, version=lambda _: 42))
        self.enterContext(patch.dict(lab.CATALOG, open_catalog=Mock(), fixtures=self.fixtures,
                                     control=self.control))
        self.enterContext(patch.dict(lab.GEO, import_bundle=self.geo_import, check_store=self.check_geo))
        self.enterContext(patch.dict(lab.CATALOG['SUBSCRIPTION'], pick_file=self.pick))
        self.shell = self.enterContext(patch.object(lab, 'shell', side_effect=self.command))
        self.ui = self.enterContext(patch.object(lab, 'ui', side_effect=lambda label, *a, **k: label))
        self.tap = self.enterContext(patch.object(lab, 'tap'))
        self.reads = []

    def command(self, cmd, **kwargs):
        if cmd == 'run-as app.velum cat no_backup/profiles.json':
            self.reads.append(self.shell.call_args_list.count(call('am force-stop app.velum')))
            return json.dumps(dict(profiles=[], subscriptions=[], settings=self.settings)).encode()
        self.assertNotIn('run-as', cmd)
        self.assertNotIn('vpn', cmd.lower())
        return b''

    def test_refuse_before_install(self):
        self.args.disposable = False
        with self.assertRaisesRegex(Failure, 'disposable'):
            lab.run(self.args)
        self.args.disposable = True
        other = self.args.catalog / 'other.json'
        other.write_bytes(b'{}')
        with patch.object(lab, 'EXAMPLE', other), self.assertRaisesRegex(Failure, 'routing example'):
            lab.run(self.args)
        self.fixtures.side_effect = Failure('Wrong SHA-256')
        with self.assertRaisesRegex(Failure, 'SHA-256'):
            lab.run(self.args)
        self.install.assert_not_called()
        self.shell.assert_not_called()

    def test_document_ui_save_and_restart_without_selection(self):
        self.assertEqual(self.profile['rules'], [
            dict(type='geosite', value='steam', action='proxy'),
            dict(type='geosite', value='epicgames', action='proxy'),
            dict(type='geoip', value='ru', action='direct'),
        ])
        lab.run(self.args)
        self.fixtures.assert_called_once_with(self.args.catalog, all_catalog=True)
        self.install.assert_called_once_with(self.args.apk.resolve(), 42, replace=False)
        self.geo_import.assert_called_once_with(lab.GEO['bundle'](self.files), cancel_first=False)
        self.assertEqual(self.check_geo.call_args_list, [call({}), call(self.files)])
        self.assertEqual(self.reads, [1, 2])
        self.assertEqual(self.tap.call_args_list, [call(label) for label in (
            'Настройки', 'Профили маршрутизации', 'Действия с профилем', 'Импорт из файла',
            'Сохранить', 'Настройки', 'Профили маршрутизации', 'profile card')])
        self.pick.assert_called_once()
        name = self.pick.call_args.args[0]
        self.assertRegex(name, r'^vl-[0-9a-f]{12}\.json$')
        self.shell.assert_any_call(f'cat >> /sdcard/Download/{name}', data=self.example)
        self.ui.assert_called_with('Выбор профиля', 'Основной', self.profile['name'])
        self.guard.assert_called_with(installed=True)

    def test_detect_changed_active_profile_and_reordered_rules(self):
        for key, value in [('routeProfile', self.profile['name']), ('routeMode', 'rules'),
                           ('rules', self.profile['rules']), ('routeProfiles', []),
                           ('routeProfiles', [dict(self.profile, rules=self.profile['rules'][::-1])])]:
            with self.subTest(key=key), patch.dict(self.settings, {key: value}):
                with self.assertRaises(Failure):
                    lab.check_profile(self.profile)

    def test_picker_failure_cleans_only_staged_file(self):
        self.pick.side_effect = Failure('picker failed')
        with self.assertRaisesRegex(Failure, 'picker failed'):
            lab.run(self.args)
        path = '/sdcard/Download/' + self.pick.call_args.args[0]
        self.shell.assert_any_call(f'umask 077; set -C; : > {path}')
        self.guard.assert_called_with(installed=True)
        self.shell.assert_called_with(f'rm -f {path} && test ! -e {path}')
        self.assertNotIn(call('Сохранить'), self.tap.call_args_list)

    def test_failed_guard_prevents_cleanup_on_unknown_device(self):
        self.guard.side_effect = Failure('guard failed')
        with self.assertRaisesRegex(Failure, 'guard failed'):
            lab.import_profile(self.example)
        self.assertFalse(any(c.args[0].startswith('rm ') for c in self.shell.call_args_list))


if __name__ == '__main__':
    unittest.main()
