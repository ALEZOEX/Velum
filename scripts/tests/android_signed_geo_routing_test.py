"""Offline checks for importing a reviewed profile on the signed Geo path."""
from argparse import Namespace
import importlib.util
from pathlib import Path
import tempfile
import unittest
from unittest.mock import Mock, call, patch


spec = importlib.util.spec_from_file_location(
    'signed_geo', Path(__file__).resolve().parents[1] / 'test-android-signed-geo.py')
lab = importlib.util.module_from_spec(spec)
spec.loader.exec_module(lab)
Failure = lab.LAB['Failure']


class SignedGeoRoutingTests(unittest.TestCase):
    def setUp(self):
        self.enterContext(patch('subprocess.Popen', side_effect=AssertionError('Offline only')))
        self.enterContext(patch('builtins.print'))
        root = Path(self.enterContext(tempfile.TemporaryDirectory()))
        self.args = Namespace(disposable=True, catalog=root, bundle=root / 'bundle.json',
                              routing_profile=root / 'profile.json')
        self.example = lab.ROUTING['EXAMPLE'].read_bytes()
        self.args.routing_profile.write_bytes(self.example)
        e = self.events = Mock()
        e.candidate.return_value = ('signed.apk', 24000)
        e.control.return_value = 'profile card'
        self.enterContext(patch.object(lab, 'candidate', e.candidate))
        self.enterContext(patch.object(lab, 'verified_bundle', return_value=b'bundle'))
        self.enterContext(patch.dict(lab.UPGRADE, install=e.install, guard=e.guard))
        self.enterContext(patch.dict(lab.CATALOG, open_catalog=e.open, exercise_all=e.exercise,
                                     control=e.control))
        self.enterContext(patch.dict(lab.CATALOG['SUBSCRIPTION'], pick_file=e.pick))
        for scope in (vars(lab), lab.BUNDLE['import_bundle'].__globals__,
                      lab.ROUTING['import_profile'].__globals__):
            self.enterContext(patch.dict(scope, ui=e.ui, shell=e.shell, tap=e.tap))

    def test_requires_full_bundle_and_reviewed_example_before_install(self):
        self.args.routing_profile.write_bytes(self.example + b' ')
        with self.assertRaisesRegex(Failure, 'routing example'):
            lab.run(self.args)
        self.args.routing_profile.write_bytes(self.example)
        self.args.bundle = None
        with self.assertRaisesRegex(Failure, '--bundle'):
            lab.run(self.args)
        self.assertFalse(self.events.mock_calls)

    def test_signed_picker_persists_profile_and_keeps_default_active(self):
        lab.run(self.args)
        e = self.events
        e.install.assert_called_once_with('signed.apk', 24000, replace=False)
        self.assertFalse(any('run-as' in c.args[0] for c in e.shell.call_args_list))
        geo, profile = (c.args[0] for c in e.pick.call_args_list)
        path = '/sdcard/Download/' + profile
        timeline = iter(e.mock_calls)
        for expected in [
            call.pick(geo), call.ui('Установлено из файла — 45 из 45.', timeout=180),
            call.shell('am force-stop app.velum'), call.open(), call.exercise(),
            call.shell('am force-stop app.velum'), call.control('Основной', 'Выбор профиля · 1'),
            call.shell(f'cat >> {path}', data=self.example),
            call.ui('Импорт из файла', unique=True), call.pick(profile),
            call.ui('Сохранить', 'Имя нового профиля', 'Отмена', unique=True, timeout=60),
            call.control('Основной', 'Выбор профиля · 2'),
            call.guard(installed=True), call.shell(f'rm -f {path} && test ! -e {path}'),
            call.shell('am force-stop app.velum'), call.control('Основной', 'Выбор профиля · 2'),
            call.tap('profile card'),
            call.ui('Выбор профиля', 'Основной', 'Домены Steam и Epic через VPN. GeoIP RU напрямую'),
            call.guard(installed=True),
        ]:
            self.assertIn(expected, timeline)


if __name__ == '__main__':
    unittest.main()
