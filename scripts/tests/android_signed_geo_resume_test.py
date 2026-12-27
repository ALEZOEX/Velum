"""Offline regression checks for signed Android routing import continuation."""
from argparse import Namespace
import importlib.util
from pathlib import Path
import tempfile
import unittest
from unittest.mock import Mock, call, patch


spec = importlib.util.spec_from_file_location(
    'signed_resume', Path(__file__).resolve().parents[1] / 'test-android-signed-geo-resume.py')
lab = importlib.util.module_from_spec(spec)
spec.loader.exec_module(lab)
Failure = lab.LAB['Failure']
NAME = 'Домены пяти игровых сервисов через VPN. GeoIP RU напрямую'


class SignedResumeTests(unittest.TestCase):
    def setUp(self):
        self.enterContext(patch('subprocess.Popen', side_effect=AssertionError('Offline only')))
        self.enterContext(patch('builtins.print'))
        root = Path(self.enterContext(tempfile.TemporaryDirectory()))
        self.args = Namespace(disposable=True, catalog=root, bundle=root / 'bundle.json')
        files = {str(i): str(i).encode() for i in range(45)}
        self.enterContext(patch.dict(lab.CATALOG, TOTAL=len(files)))
        self.bundle = lab.BUNDLE['bundle'](files)
        self.args.bundle.write_bytes(self.bundle)
        self.titles = ['GeoIP · ru', 'GeoSite · epicgames', 'GeoSite · playstation',
                       'GeoSite · riot', 'GeoSite · steam', 'GeoSite · xbox']
        e = self.events = Mock()
        e.fixtures.return_value = files
        e.candidate.return_value = ('signed.apk', 24000)
        e.ui.side_effect = self.observe
        e.control.return_value = 'card'
        self.enterContext(patch.dict(lab.LAB, isolation=e.isolation))
        self.enterContext(patch.dict(lab.SIGNED, candidate=e.candidate))
        self.enterContext(patch.dict(lab.UPGRADE, install=e.install, guard=e.guard))
        self.enterContext(patch.dict(lab.CATALOG, fixtures=e.fixtures, control=e.control,
                                     open_catalog=e.open, exercise_all=e.exercise))
        self.enterContext(patch.dict(lab.CATALOG['SUBSCRIPTION'], pick_file=e.pick))
        for scope in (vars(lab), lab.MISSING['open_profile'].__globals__,
                      lab.BUNDLE['import_bundle'].__globals__, lab.ROUTING['restart_editor'].__globals__,
                      lab.SIGNED['exercise_selection'].__globals__):
            self.enterContext(patch.dict(scope, ui=e.ui, shell=e.shell, tap=e.tap))

    def observe(self, target, *labels, **kwargs):
        if target == lab.MISSING['NOTICE']:
            return {'content-desc': '\n'.join([target, '', *self.titles, '', 'Details'])}
        return target

    def test_only_two_picks_and_explicit_selection_survives_restart(self):
        lab.run(self.args)
        e = self.events
        profile, geo = ('/sdcard/Download/' + c.args[0] for c in e.pick.call_args_list)
        self.assertNotEqual(profile, geo)
        self.assertFalse(any('run-as' in c.args[0] for c in e.shell.call_args_list))
        timeline = iter(e.mock_calls)
        for expected in [
            call.isolation(), call.fixtures(self.args.catalog, all_catalog=True),
            call.candidate(self.args), call.install('signed.apk', 24000, replace=False),
            call.control('Основной', 'Выбор профиля · 1'),
            call.shell(f'cat >> {profile}', data=lab.MISSING['PROFILE'].read_bytes()),
            call.pick(Path(profile).name), call.shell(f'rm -f {profile} && test ! -e {profile}'),
            call.tap('Открыть геобазы'), call.guard(installed=True),
            call.shell(f'cat >> {geo}', data=self.bundle), call.pick(Path(geo).name),
            call.tap('Установить (45)'), call.ui('Установлено из файла — 45 из 45.', timeout=180),
            call.shell(f'rm -f {geo} && test ! -e {geo}'),
            call.tap('Продолжить импорт профиля'), call.tap('Сохранить'),
            call.control('Основной', 'Выбор профиля · 2'), call.shell('am force-stop app.velum'),
            call.control('Основной', 'Выбор профиля · 2'), call.tap('card'), call.tap(NAME),
            call.control('Правил в работе — 6. Напрямую — 1. Проверьте правила до подключения.'),
            call.ui('Выбрать профиль', 'Разрешить прямой выход?', 'Отмена', unique=True),
            call.tap('Выбрать профиль'), call.control(NAME, 'Выбор профиля · 2'),
            call.shell('am force-stop app.velum'), call.control(NAME, 'Выбор профиля · 2'),
            call.tap('Основной'), call.control('Основной', 'Выбор профиля · 2'),
            call.shell('am force-stop app.velum'), call.control('Основной', 'Выбор профиля · 2'),
            call.ui('Выбор профиля', 'Основной', NAME), call.guard(installed=True),
            call.shell('am force-stop app.velum'), call.open(), call.exercise(), call.guard(installed=True),
        ]:
            self.assertIn(expected, timeline)

    def test_isolation_failure_prevents_staging(self):
        self.events.isolation.side_effect = Failure('not isolated')
        with self.assertRaisesRegex(Failure, 'not isolated'):
            lab.run(self.args)
        self.assertEqual(self.events.mock_calls, [call.isolation()])

    def test_refuses_modified_bundle_before_install(self):
        self.args.bundle.write_bytes(self.bundle + b' ')
        with self.assertRaisesRegex(Failure, 'differs'):
            lab.run(self.args)
        self.events.install.assert_not_called()

    def test_rejects_untrusted_candidate_before_install(self):
        self.events.candidate.side_effect = Failure('Signing certificate mismatch')
        with self.assertRaisesRegex(Failure, 'certificate mismatch'):
            lab.run(self.args)
        self.events.install.assert_not_called()

    def test_wrong_missing_title_stops_before_geo(self):
        self.titles[-1] = 'GeoIP · by'
        with self.assertRaisesRegex(Failure, 'Unexpected missing'):
            lab.run(self.args)
        self.events.pick.assert_called_once()
        self.assertNotIn(call('Открыть геобазы'), self.events.tap.call_args_list)

    def test_partial_install_stops_and_removes_bundle(self):
        def observe(target, *labels, **kwargs):
            if target == 'Установлено из файла — 45 из 45.':
                raise Failure('partial install')
            return self.observe(target, *labels, **kwargs)

        self.events.ui.side_effect = observe
        with self.assertRaisesRegex(Failure, 'partial install'):
            lab.run(self.args)
        path = '/sdcard/Download/' + self.events.pick.call_args.args[0]
        self.events.shell.assert_called_with(f'rm -f {path} && test ! -e {path}')
        self.assertNotIn(call('Продолжить импорт профиля'), self.events.tap.call_args_list)

    def test_no_retry_when_resume_missing(self):
        def observe(target, *labels, **kwargs):
            if target == 'Продолжить импорт профиля':
                raise Failure('no resume action')
            return self.observe(target, *labels, **kwargs)

        self.events.ui.side_effect = observe
        with self.assertRaisesRegex(Failure, 'no resume'):
            lab.run(self.args)
        self.assertEqual(self.events.pick.call_count, 2)
        self.assertNotIn(call('Сохранить'), self.events.tap.call_args_list)

    def test_auto_activation_stops_before_explicit_switch(self):
        self.events.control.side_effect = ['card', Failure('default changed')]
        with self.assertRaisesRegex(Failure, 'default changed'):
            lab.run(self.args)
        self.events.control.assert_called_with('Основной', 'Выбор профиля · 2')
        self.assertNotIn(call(NAME), self.events.tap.call_args_list)


if __name__ == '__main__':
    unittest.main()
