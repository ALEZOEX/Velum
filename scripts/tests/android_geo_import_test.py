"""Offline checks for the disposable Android Geo picker probe."""
from argparse import Namespace
import hashlib
import importlib.util
from pathlib import Path
from tempfile import TemporaryDirectory
import unittest
from unittest.mock import Mock, call, patch


spec = importlib.util.spec_from_file_location(
    'geo_import', Path(__file__).resolve().parents[1] / 'test-android-geo-import.py')
lab = importlib.util.module_from_spec(spec)
spec.loader.exec_module(lab)
Failure = lab.LAB['Failure']


class GeoImportTests(unittest.TestCase):
    def setUp(self):
        self.enterContext(patch('subprocess.Popen', side_effect=AssertionError('Offline only')))
        self.enterContext(patch('builtins.print'))
        root = Path(self.enterContext(TemporaryDirectory()))
        self.args = Namespace(disposable=True, invalid=False, apk=Path(__file__), catalog=root)
        self.files = {}
        pins = {}
        for key, raw in [('geoip:ru', b'["172.16.0.0/16"]\n'),
                         ('geosite:epicgames', b'["epicgames.example"]\n')]:
            digest = hashlib.sha256(raw).hexdigest()
            pins[key] = digest
            (root / (digest + '.json')).write_bytes(raw)
            self.files[digest] = raw
        self.ru, self.epic = pins.values()
        self.enterContext(patch.dict(lab.PINS, pins))
        self.install, self.guard, self.pick = Mock(), Mock(), Mock()
        self.open, self.exercise = Mock(), Mock()
        self.enterContext(patch.dict(lab.UPGRADE, install=self.install, guard=self.guard, version=lambda _: 42))
        self.enterContext(patch.dict(lab.CATALOG, catalog_pins=lambda: pins, open_catalog=self.open,
                                     control=Mock(), exercise=self.exercise))
        self.enterContext(patch.dict(lab.CATALOG['SUBSCRIPTION'], pick_file=self.pick))
        self.shell = self.enterContext(patch.object(lab, 'shell'))
        self.ui = self.enterContext(patch.object(lab, 'ui', return_value={
            'bounds': '[10,20][30,40]', 'enabled': 'true'}))
        self.enterContext(patch.object(lab, 'tap'))
        self.shell.return_value = b''

    def test_requires_disposable_and_two_verified_inputs_before_install(self):
        self.args.disposable = False
        with self.assertRaisesRegex(Failure, 'disposable'):
            lab.run(self.args)
        self.args.disposable = True
        (self.args.catalog / (self.epic + '.json')).write_bytes(b'wrong')
        with self.assertRaisesRegex(Failure, 'Wrong SHA-256 for geosite:epicgames'):
            lab.run(self.args)
        self.shell.assert_not_called()
        self.install.assert_not_called()

    def test_stale_catalog_stops_before_install(self):
        with patch.dict(lab.CATALOG, catalog_pins=lambda: {'geoip:ru': self.ru}):
            with self.assertRaisesRegex(Failure, 'Stale Geo fixtures'):
                lab.run(self.args)
        self.install.assert_not_called()
        self.shell.assert_not_called()

    def test_cancel_import_and_restart(self):
        self.exercise_import()

    def test_reject_same_size_then_retry_and_restart(self):
        self.args.invalid = True
        self.exercise_import()

    def exercise_import(self):
        installed, staged = {}, {}
        picked = []
        snapshots = []

        def command(cmd, **kwargs):
            if cmd.startswith('cat >> '):
                staged[Path(cmd.split()[-1]).name] = kwargs['data']
            if cmd.startswith('rm -f '):
                staged.pop(Path(cmd.split()[2]).name)
            if cmd.startswith('run-as app.velum sh'):
                snapshots.append(list(installed))
                return b''.join((key + '.json\n').encode() for key in installed)
            if cmd.startswith('run-as app.velum cat'):
                return installed[Path(cmd).stem]
            if cmd == 'am force-stop app.velum':
                self.assertFalse(staged)
                self.assertEqual(installed, self.files)
            self.assertNotIn('no_backup', cmd)
            return b''

        def pick(name):
            self.assertEqual(list(staged), [name])
            data = staged[name]
            picked.append(data)
            if self.args.invalid and len(picked) == 1:
                return
            installed[hashlib.sha256(data).hexdigest()] = data

        self.shell.side_effect = command
        self.pick.side_effect = pick
        lab.run(self.args)
        self.install.assert_called_once_with(self.args.apk.resolve(), 42, replace=False)
        self.assertEqual(self.open.call_count, 2)
        empty = [[], []]
        if self.args.invalid:
            damaged = picked.pop(0)
            self.assertEqual(len(damaged), len(self.files[self.ru]))
            self.assertNotEqual(hashlib.sha256(damaged).hexdigest(), self.ru)
            empty.append([])
            self.ui.assert_has_calls([
                call('Набор не прошёл проверку контрольной суммы или размера.',
                     lab.SINGLE, 'GeoIP · ru', timeout=60),
                call('GeoIP · ru', lab.SINGLE, unique=True),
                call('Из файла', lab.SINGLE, 'GeoIP · ru', 'Скачать', unique=True),
                call('Выбрать JSON', unique=True),
                call('Установлен и проверен', lab.SINGLE, 'GeoIP · ru', timeout=60),
            ])
        self.assertEqual(picked, list(self.files.values()))
        self.assertEqual(snapshots, empty + [[self.ru], list(self.files), list(self.files)])
        self.shell.assert_any_call('input keyevent BACK')
        self.shell.assert_any_call('am force-stop app.velum')
        self.ui.assert_any_call('Downloads', alternative_targets=('Recent',), system=True,
                                package='com.android.documentsui')
        self.assertEqual(self.ui.call_args_list.count(call('Выбрать JSON', unique=True)),
                         4 if self.args.invalid else 3)
        for title in ('GeoIP · ru', 'GeoSite · epicgames'):
            self.ui.assert_any_call('Установлен и проверен', lab.SINGLE, title, timeout=60)
        self.exercise.assert_called_once_with()
        self.guard.assert_called_with(installed=True)

    def test_rejection_with_leftover_file_stops_before_retry(self):
        self.args.invalid = True

        def command(cmd, **kwargs):
            if self.pick.called and cmd.startswith('run-as app.velum sh'):
                return b'unexpected.json\n'
            return b''

        self.shell.side_effect = command
        with self.assertRaisesRegex(Failure, 'Unexpected installed'):
            lab.run(self.args)
        self.pick.assert_called_once()
        name = self.pick.call_args.args[0]
        path = '/sdcard/Download/' + name
        self.shell.assert_any_call(f'rm -f {path} && test ! -e {path}')
        self.exercise.assert_not_called()

    def test_cleanup_after_picker_failure(self):
        self.pick.side_effect = Failure('no file')
        with self.assertRaisesRegex(Failure, 'no file'):
            lab.run(self.args)
        name = self.pick.call_args.args[0]
        self.assertRegex(name, r'^vl-[0-9a-f]{12}\.json$')
        path = '/sdcard/Download/' + name
        self.shell.assert_any_call(f'umask 077; set -C; : > {path}')
        self.guard.assert_called_once_with(installed=True)
        self.shell.assert_called_with(f'rm -f {path} && test ! -e {path}')
        self.exercise.assert_not_called()

    def test_store_rejects_extra_files_and_modified_bytes(self):
        names = b''.join((key + '.json\n').encode() for key in self.files)
        self.shell.side_effect = [names + b'extra\n', names, self.files[self.ru], b'wrong']
        with self.assertRaisesRegex(Failure, 'Unexpected installed'):
            lab.check_store(self.files)
        with self.assertRaisesRegex(Failure, 'bytes differ'):
            lab.check_store(self.files)


if __name__ == '__main__':
    unittest.main()
