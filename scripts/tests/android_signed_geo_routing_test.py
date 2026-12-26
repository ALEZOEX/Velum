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
FIVE_GAMES = lab.ROUTING['EXAMPLE'].with_name('five-games-proxy-ru-direct.json')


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

    def test_selection_requires_explicit_pinned_profile_before_install(self):
        self.args.apply_routing_profile = True
        self.args.routing_profile = None
        with self.assertRaisesRegex(Failure, 'requires --routing-profile'):
            lab.run(self.args)
        self.assertFalse(self.events.mock_calls)

    def test_selection_checks_direct_consent_and_both_restarts(self):
        self.check_selection('Домены Steam и Epic через VPN. GeoIP RU напрямую', 3)

    def test_five_games_picker_checks_six_rules_and_restores_default(self):
        self.args.routing_profile = FIVE_GAMES
        self.check_selection('Домены пяти игровых сервисов через VPN. GeoIP RU напрямую', 6)

    def check_selection(self, name, rule_count):
        self.args.apply_routing_profile = True
        e = self.events
        e.ui.side_effect = lambda target, *labels, **kwargs: target
        lab.run(self.args)
        _, profile = (c.args[0] for c in e.pick.call_args_list)
        self.assertFalse(any('run-as' in c.args[0] for c in e.shell.call_args_list))
        timeline = iter(e.mock_calls)
        for expected in [
            call.shell(f'cat >> /sdcard/Download/{profile}', data=self.args.routing_profile.read_bytes()),
            call.pick(profile), call.control('Основной', 'Выбор профиля · 2'),
            call.shell('am force-stop app.velum'), call.control('Основной', 'Выбор профиля · 2'),
            call.ui('Выбор профиля', 'Основной', name), call.guard(installed=True),
            call.tap(name),
            call.control(f'Правил в работе — {rule_count}. Напрямую — 1. Проверьте правила до подключения.'),
            call.ui('Выбрать профиль', 'Разрешить прямой выход?', 'Отмена', unique=True),
            call.tap('Выбрать профиль'), call.control(name, 'Выбор профиля · 2'),
            call.guard(installed=True), call.shell('am force-stop app.velum'),
            call.shell('am start -W -n app.velum/.MainActivity', timeout=45),
            call.tap('Настройки'), call.tap('Профили маршрутизации'),
            call.control(name, 'Выбор профиля · 2'), call.tap('profile card'),
            call.tap('Основной'), call.control('Основной', 'Выбор профиля · 2'),
            call.guard(installed=True), call.shell('am force-stop app.velum'),
            call.control('Основной', 'Выбор профиля · 2'), call.tap('profile card'),
            call.ui('Выбор профиля', 'Основной', name), call.guard(installed=True),
        ]:
            self.assertIn(expected, timeline)

    def test_selection_stops_without_direct_warning(self):
        self.args.apply_routing_profile = True

        def observe(target, *labels, **kwargs):
            if 'Разрешить прямой выход?' in labels:
                raise Failure('missing warning')
            return target

        self.events.ui.side_effect = observe
        with self.assertRaisesRegex(Failure, 'missing warning'):
            lab.run(self.args)
        self.assertNotIn(call.tap('Выбрать профиль'), self.events.mock_calls)

    def test_signed_picker_persists_profile_and_keeps_default_active(self):
        lab.run(self.args)
        e = self.events
        e.install.assert_called_once_with('signed.apk', 24000, replace=False)
        self.assertFalse(any('run-as' in c.args[0] for c in e.shell.call_args_list))
        self.assertFalse(any(c.args[0] == 'Выбрать профиль' for c in e.ui.call_args_list))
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
