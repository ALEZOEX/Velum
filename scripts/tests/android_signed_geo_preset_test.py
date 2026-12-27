"""Offline regression checks for signed Android built-in Geo preset."""
from argparse import Namespace
import importlib.util
from pathlib import Path
import tempfile
import unittest
from unittest.mock import Mock, call, patch


spec = importlib.util.spec_from_file_location(
    'signed_preset', Path(__file__).resolve().parents[1] / 'test-android-signed-geo-preset.py')
lab = importlib.util.module_from_spec(spec)
spec.loader.exec_module(lab)
Failure = lab.LAB['Failure']
NAME = 'Домены пяти игровых сервисов через VPN. GeoIP RU напрямую'


class SignedPresetTests(unittest.TestCase):
    def setUp(self):
        self.enterContext(patch('subprocess.Popen', side_effect=AssertionError('Offline only')))
        self.enterContext(patch('builtins.print'))
        root = Path(self.enterContext(tempfile.TemporaryDirectory()))
        self.args = Namespace(disposable=True, preview=4, selected_import=False,
                              catalog=root, bundle=root / 'bundle.json')
        files = {str(i): str(i).encode() for i in range(45)}
        self.enterContext(patch.dict(lab.CATALOG, TOTAL=len(files)))
        self.bundle = lab.BUNDLE['bundle'](files)
        self.args.bundle.write_bytes(self.bundle)
        self.titles = ['GeoIP · ru', 'GeoSite · epicgames', 'GeoSite · playstation',
                       'GeoSite · riot', 'GeoSite · steam', 'GeoSite · xbox']
        e = self.events = Mock()
        e.fixtures.return_value = files
        e.candidate.return_value = ('signed.apk', 19003)
        e.ui.side_effect = self.observe
        e.control.return_value = 'card'
        self.enterContext(patch.dict(lab.LAB, isolation=e.isolation))
        self.enterContext(patch.dict(lab.SIGNED, candidate=e.candidate))
        self.enterContext(patch.dict(lab.UPGRADE, install=e.install, guard=e.guard))
        self.enterContext(patch.dict(lab.CATALOG, fixtures=e.fixtures, control=e.control,
                                     open_catalog=e.open, exercise_all=e.exercise))
        self.first = {'content-desc': 'Выбранные напрямую', 'enabled': 'true',
                      'bounds': '[0,200][500,400]'}
        self.last = {'content-desc': 'Steam и Epic через VPN\nDetails', 'enabled': 'true',
                     'bounds': '[0,600][500,800]'}
        self.target = {'content-desc': 'Пять игровых сервисов через VPN\nDetails',
                       'bounds': '[0,700][500,900]', 'enabled': 'true'}
        e.screens.return_value = [[], [self.last, self.first], [self.target]]
        self.enterContext(patch.dict(lab.CATALOG['SUBSCRIPTION'], pick_file=e.pick,
                                     app_screens=e.screens))
        for scope in (vars(lab),
                      lab.BUNDLE['import_bundle'].__globals__, lab.ROUTING['restart_editor'].__globals__,
                      lab.SIGNED['exercise_selection'].__globals__):
            self.enterContext(patch.dict(scope, ui=e.ui, shell=e.shell, tap=e.tap))

    def observe(self, target, *labels, **kwargs):
        if target == lab.MISSING['NOTICE']:
            return {'content-desc': '\n'.join([target, '', *self.titles, '', 'Details'])}
        return target

    def test_sheet_scroll_single_bundle_pick_and_explicit_activation(self):
        self.check_import([])
        self.assertNotIn(call('Выбрать для импорта (6)'), self.events.tap.call_args_list)

    def test_import_with_six_selected_keeps_explicit_activation(self):
        self.args.selected_import = True
        self.check_import([
            call.tap('Выбрать для импорта (6)'),
            call.ui('Импорт геобаз из файла', 'Скачать выбранные (6)', 'Отменить выбор', unique=True),
        ])
        self.assertNotIn(call('Отменить выбор'), self.events.tap.call_args_list)
        self.assertNotIn(call('Скачать выбранные (6)'), self.events.tap.call_args_list)

    def check_import(self, selection):
        lab.run(self.args)
        e = self.events
        e.pick.assert_called_once()
        geo = '/sdcard/Download/' + e.pick.call_args.args[0]
        self.assertEqual([c.kwargs['data'] for c in e.shell.call_args_list if 'data' in c.kwargs],
                         [self.bundle])
        self.assertFalse(any('run-as' in c.args[0] for c in e.shell.call_args_list))
        timeline = iter(e.mock_calls)
        for expected in [
            call.isolation(), call.fixtures(self.args.catalog, all_catalog=True),
            call.candidate(self.args), call.install('signed.apk', 19003, replace=False),
            call.control('Основной', 'Выбор профиля · 1'), call.tap('Готовые режимы'),
            call.shell('input swipe 250 700 250 350 400'), call.tap(self.target),
            call.ui(lab.MISSING['NOTICE'], 'Нужны геобазы', 'Открыть геобазы', 'Отмена',
                    unique=True, timeout=60),
            call.tap('Открыть геобазы'),
            call.ui('Выбрать для импорта (6)', lab.MISSING['HEADER'], lab.BUNDLE['IMPORT'], unique=True),
            *selection,
            call.guard(installed=True),
            call.shell(f'cat >> {geo}', data=self.bundle),
            call.tap('Импорт геобаз из файла'), call.pick(Path(geo).name),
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

    def test_missing_selected_import_stops_without_cancelling_selection(self):
        def observe(target, *labels, **kwargs):
            if target == 'Импорт геобаз из файла' and 'Скачать выбранные (6)' in labels:
                raise Failure('no file action with selection')
            return self.observe(target, *labels, **kwargs)

        self.args.selected_import = True
        self.events.ui.side_effect = observe
        with self.assertRaisesRegex(Failure, 'no file action'):
            lab.run(self.args)
        self.events.tap.assert_called_with('Выбрать для импорта (6)')
        self.events.pick.assert_not_called()

    def test_unverified_bundle_stops_before_install(self):
        self.args.bundle.write_bytes(self.bundle + b' ')
        with self.assertRaisesRegex(Failure, 'differs'):
            lab.run(self.args)
        self.events.install.assert_not_called()
        self.events.pick.assert_not_called()

    def test_visible_preset_needs_no_swipe(self):
        self.events.screens.return_value = [[self.first, self.target]]
        lab.choose_preset()
        self.events.shell.assert_not_called()
        self.events.tap.assert_called_with(self.target)

    def test_duplicate_target_stops_before_selection(self):
        self.events.screens.return_value = [[self.target, self.target]]
        with self.assertRaisesRegex(Failure, 'Ambiguous'):
            lab.run(self.args)
        self.events.tap.assert_called_with('Готовые режимы')
        self.events.pick.assert_not_called()

    def test_missing_preset_stops_after_bounded_scroll(self):
        self.events.screens.return_value = [[self.first]] * 10
        with self.assertRaisesRegex(Failure, 'after scrolling'):
            lab.choose_preset()
        self.assertEqual(self.events.shell.call_count, 6)
        self.events.tap.assert_called_once_with('Готовые режимы')

    def test_missing_extra_or_duplicate_dataset_stops_before_picker(self):
        for titles in (self.titles[:-1], self.titles + ['GeoIP · by'],
                       self.titles[:-1] + [self.titles[0]], self.titles[:-1] + ['GeoIP · by']):
            with self.subTest(titles=titles):
                self.titles = titles
                with self.assertRaisesRegex(Failure, 'Unexpected missing'):
                    lab.run(self.args)
                self.events.pick.assert_not_called()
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
        self.events.pick.assert_called_once()
        self.assertNotIn(call('Сохранить'), self.events.tap.call_args_list)

    def test_auto_activation_stops_before_explicit_switch(self):
        self.events.control.side_effect = ['card', Failure('default changed')]
        with self.assertRaisesRegex(Failure, 'default changed'):
            lab.run(self.args)
        self.events.control.assert_called_with('Основной', 'Выбор профиля · 2')
        self.assertNotIn(call(NAME), self.events.tap.call_args_list)


if __name__ == '__main__':
    unittest.main()
