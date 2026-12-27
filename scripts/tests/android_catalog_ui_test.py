"""Offline checks for the disposable Android geo catalog scenarios."""
from argparse import Namespace
import hashlib
import importlib.util
from pathlib import Path
from tempfile import TemporaryDirectory
import unittest
from unittest.mock import MagicMock, Mock, call, patch


spec = importlib.util.spec_from_file_location(
    'catalog_ui', Path(__file__).resolve().parents[1] / 'test-android-catalog-ui.py')
lab = importlib.util.module_from_spec(spec)
spec.loader.exec_module(lab)
Failure = lab.LAB['Failure']


class CatalogUITests(unittest.TestCase):
    def setUp(self):
        self.enterContext(patch('subprocess.Popen', side_effect=AssertionError('Offline only')))
        self.shell = self.enterContext(patch.object(lab, 'shell'))
        self.install, self.guard = Mock(), Mock()
        self.enterContext(patch.dict(lab.UPGRADE, install=self.install, guard=self.guard, version=lambda _: 42))
        self.enterContext(patch.object(lab, 'open_catalog'))
        self.args = Namespace(disposable=True, apk=Path(__file__), catalog=MagicMock(),
                              corrupt=True, all_catalog=False, select=False)
        self.ip, self.epic = b'["ru"]', b'["epicgames"]'
        pins = {'geoip:ru': hashlib.sha256(self.ip).hexdigest(),
                'geosite:epicgames': hashlib.sha256(self.epic).hexdigest()}
        self.enterContext(patch.dict(lab.PINS, pins))
        self.paths = {}
        for digest, data in zip(pins.values(), (self.ip, self.epic)):
            path = Mock()
            path.is_symlink.return_value = False
            path.stat.return_value.st_size = len(data)
            path.read_bytes.return_value = data
            self.paths[digest + '.json'] = path
        self.args.catalog.__truediv__.side_effect = self.paths.__getitem__

    def test_requires_disposable_before_reading_or_installing(self):
        self.args.disposable = False
        with self.assertRaises(Failure):
            lab.run(self.args)
        self.args.catalog.__truediv__.assert_not_called()
        self.install.assert_not_called()
        self.shell.assert_not_called()

    def test_corrupt_mode_still_verifies_original_epic_before_install(self):
        path = self.paths[lab.PINS['geosite:epicgames'] + '.json']
        path.read_bytes.return_value = b'private input'
        with self.assertRaisesRegex(Failure, '^Wrong SHA-256 for geosite:epicgames$'):
            lab.run(self.args)
        self.install.assert_not_called()
        self.shell.assert_not_called()

    def test_active_catalog_has_expected_pins(self):
        pins = lab.catalog_pins()
        self.assertEqual(len(set(pins.values())), 47)
        self.assertEqual(pins['geosite:steam'],
                         '2bd04a45e29aa2ce25f568083c6ed85272b354dba0c1a1281a8a5cfa83632d5f')
        self.assertIn('geoip:ru', pins)
        self.assertIn('geosite:epicgames', pins)
        self.assertIn('geosite:category-ads', pins)
        self.assertIn('geosite:win-spy', pins)

    def test_all_catalog_validates_last_file_before_seeding_private_cache(self):
        self.args.all_catalog, self.args.corrupt = True, False
        root = self.args.catalog = Path(self.enterContext(TemporaryDirectory()))
        pins = {}
        for name in lab.catalog_pins():
            family, key = name.split(':')
            (root / family).mkdir(exist_ok=True)
            path = root / family / (key + '.json')
            path.write_bytes(name.encode())
            pins[name] = hashlib.sha256(name.encode()).hexdigest()
        with patch.object(lab, 'catalog_pins', return_value=pins), patch.object(lab, 'exercise_all') as check:
            path.write_bytes(b'wrong')
            with self.assertRaisesRegex(Failure, 'Wrong SHA-256 for ' + name):
                lab.run(self.args)
            self.install.assert_not_called()
            self.shell.assert_not_called()
            path.write_bytes(name.encode())
            lab.run(self.args)
        writes = self.shell.call_args_list[1:]
        self.assertEqual(len(writes), len(pins))
        for command, (name, digest) in zip(writes, pins.items()):
            self.assertIn('run-as app.velum', command.args[0])
            self.assertIn('set -C; cat >no_backup/geo/' + digest + '.json', command.args[0])
            self.assertEqual(command.kwargs['data'], name.encode())
        check.assert_called_once_with()
        self.guard.assert_called_once_with(installed=True)

    def test_all_catalog_searches_verified_rows_and_clears_before_error_count(self):
        with patch.object(lab, 'select_status') as status, patch.object(lab, 'ui') as ui, \
                patch.object(lab, 'control'), patch.object(lab, 'tap'), patch('builtins.print'):
            lab.exercise_all()
        self.assertEqual(status.call_args_list, [call('Установлены'), call('С ошибками')])
        self.assertEqual(self.shell.call_args_list, [
            call(f'input text {query} && input keyevent ENTER')
            for query in ('geoip:ru', 'epicgames', 'steam', 'category-ads', 'win-spy')])
        total = call('Установлены · найдено 47 из 47')
        expected = [total]
        for title in ('GeoIP · ru', 'GeoSite · epicgames', 'GeoSite · steam',
                      'GeoSite · category-ads', 'GeoSite · win-spy'):
            expected.extend([call('Установлены · найдено 1 из 47', title, 'Установлен и проверен'),
                             call('Очистить поиск', unique=True), total])
        self.assertEqual(ui.call_args_list, [*expected, call('С ошибками · найдено 0 из 47')])

    def select_batch(self, total=23723, extra=b''):
        self.args.select, self.args.corrupt = True, False
        start, leave = 'Выбрать наборы', 'Отменить выбор'
        header = 'Наборы GeoIP и GeoSite'
        all_rows, one = ('Все наборы · найдено ' + n + ' из 45' for n in ('45', '1'))
        empty, single, pair = (f'Скачать выбранные ({n})' for n in range(3))
        clear = 'Очистить поиск'
        dialog = ('Скачать выбранные наборы?', 'Отмена', 'Скачать наборы',
                  'Правила, режим и подключение не изменятся.&#10;&#10;'
                  'GeoIP · by · Скачать · 21642 байт&#10;GeoSite · steam · Скачать · 2081 байт&#10;'
                  f'Всего — {total} байт.&#10;&#10;Источник — raw.githubusercontent.com/MetaCubeX/meta-rules-dat. '
                  'Служба проверит SHA-256 каждого набора.')
        snapshots = iter([
            (start, header), (empty, all_rows, leave),
            ('GeoIP · by&#10;Скачать · 21642 байт', one, leave), (clear, single), (all_rows,),
            ('GeoSite · steam&#10;Скачать · 2081 байт', one, leave), (clear, pair), (all_rows,),
            (pair, all_rows), dialog, dialog, (leave, pair, all_rows),
            (start, header), (empty, all_rows, leave), (leave, empty),
            (header, start, 'Фильтр по состоянию'),
        ])

        def dump(command):
            self.assertIn('uiautomator dump', command)
            nodes = ''.join(f'<node package="app.velum" content-desc="{label}" '
                            f'enabled="{str(label != empty).lower()}"/>' for label in next(snapshots))
            return ('<hierarchy>' + nodes + '</hierarchy>').encode()

        field = {'text': 'search'}
        self.shell.return_value = b''.join((name + '\n').encode() for name in self.paths) + extra
        self.tapped = []
        with patch.dict(lab.ui.__globals__, shell=dump), patch('time.sleep'), \
                patch.object(lab, 'control', return_value=field), patch('builtins.print'), \
                patch.object(lab, 'tap', side_effect=lambda node: self.tapped.append(lab.LAB['label'](node))):
            lab.run(self.args)
        self.assertEqual(list(snapshots), [])
        self.assertEqual(self.tapped, [start, 'search', 'GeoIP · by', clear, 'search', 'GeoSite · steam',
                                       clear, pair, 'Отмена', leave, start, leave])

    def test_select_cancels_explicit_pair_and_checks_cache_after_clearing(self):
        self.select_batch()
        self.assertEqual(self.shell.call_args_list[3:], [
            call('input text geoip:by && input keyevent ENTER'),
            call('input text steam && input keyevent ENTER'),
            call('run-as app.velum ls -1A no_backup/geo')])
        self.guard.assert_called_once_with(installed=True)

    def test_select_rejects_bad_total_before_acting_on_dialog(self):
        with self.assertRaisesRegex(Failure, 'Unexpected batch contents'):
            self.select_batch(total=23724)
        self.assertEqual(self.tapped[-1], 'Скачать выбранные (2)')

    def test_select_rejects_new_hidden_cache_file_after_cancel(self):
        with self.assertRaisesRegex(Failure, '^Unexpected geo cache contents after cancellation$'):
            self.select_batch(extra=b'.temporary\n')
        self.assertNotIn('Скачать наборы', self.tapped)

    def test_failed_install_prevents_seeding(self):
        self.install.side_effect = Failure('not a clean AVD')
        with self.assertRaises(Failure):
            lab.run(self.args)
        self.shell.assert_not_called()

    def test_only_epic_payload_changes_on_fresh_install(self):
        for corrupt in (False, True):
            with self.subTest(corrupt=corrupt), patch.object(lab, 'exercise') as normal, \
                    patch.object(lab, 'exercise_corrupt') as damaged:
                self.args.corrupt = corrupt
                self.shell.reset_mock()
                lab.run(self.args)
                self.install.assert_called_with(self.args.apk.resolve(), 42, replace=False)
                mkdir, ip, epic = self.shell.call_args_list
                self.assertIn('mkdir no_backup/geo', mkdir.args[0])
                for command, digest in zip((ip, epic), lab.PINS.values()):
                    self.assertIn('set -C; cat >no_backup/geo/' + digest + '.json', command.args[0])
                self.assertEqual(ip.kwargs['data'], self.ip)
                payload = epic.kwargs['data']
                self.assertEqual(len(payload), len(self.epic))
                self.assertEqual(payload != self.epic, corrupt)
                self.assertEqual((normal.called, damaged.called), (not corrupt, corrupt))
                self.guard.assert_called_with(installed=True)
                for path in self.paths.values():
                    path.write_bytes.assert_not_called()

    def test_corrupt_filter_waits_for_matching_snapshot_and_never_taps_retry(self):
        menu = ('Все наборы', 'Установлены', 'Не скачаны', 'С ошибками')
        button = ('Фильтр по состоянию',)
        snapshots = iter([
            button, menu, ('Установлены · найдено 1 из 47', 'GeoIP · ru', 'Установлен и проверен'),
            button, menu, ('Не скачаны · найдено 45 из 47',),
            button, menu,
            ('С ошибками · найдено 1 из 47', 'GeoSite · steam', 'Скачать заново',
             'Набор не прошёл проверку контрольной суммы или размера.'),
            ('С ошибками · найдено 1 из 47', 'GeoSite · epicgames', 'Скачать заново'),
            ('С ошибками · найдено 1 из 47', 'GeoSite · epicgames', 'Скачать заново',
             'Набор не прошёл проверку контрольной суммы или размера.'),
        ])

        def dump(command):
            self.assertIn('uiautomator dump', command)
            nodes = ''.join(f'<node package="app.velum" text="{label}" enabled="true"/>'
                            for label in next(snapshots))
            return ('<hierarchy>' + nodes + '</hierarchy>').encode()

        with patch.dict(lab.ui.__globals__, shell=dump), patch('time.sleep'), \
                patch.object(lab, 'tap') as tap, patch('builtins.print'):
            lab.exercise_corrupt()
        self.assertEqual(list(snapshots), [])
        self.assertEqual([lab.LAB['label'](c.args[0]) for c in tap.call_args_list],
                         [label for status in menu[1:] for label in (*button, status)])

    def test_disabled_retry_fails_without_exposing_visible_text(self):
        with patch.object(lab, 'select_status'), patch.object(lab, 'ui', return_value={
                'enabled': 'false', 'text': 'private input'}), \
                self.assertRaisesRegex(Failure, '^Expected an enabled retry action$'):
            lab.exercise_corrupt()


if __name__ == '__main__':
    unittest.main()
