"""Offline checks for the disposable Android Geo bundle probe."""
from argparse import Namespace
import hashlib
import importlib.util
import json
from pathlib import Path
from tempfile import TemporaryDirectory
import unittest
from unittest.mock import Mock, call, patch


spec = importlib.util.spec_from_file_location(
    'geo_bundle', Path(__file__).resolve().parents[1] / 'test-android-geo-bundle.py')
lab = importlib.util.module_from_spec(spec)
spec.loader.exec_module(lab)
Failure = lab.LAB['Failure']


class GeoBundleTests(unittest.TestCase):
    def setUp(self):
        self.enterContext(patch('subprocess.Popen', side_effect=AssertionError('Offline only')))
        self.enterContext(patch('builtins.print'))
        root = Path(self.enterContext(TemporaryDirectory()))
        self.args = Namespace(disposable=True, apk=Path(__file__), catalog=root)
        self.files = {}
        pins = {}
        for i in range(45):
            raw = f'["пример", "{i}"]\r\n'.encode()
            digest = hashlib.sha256(raw).hexdigest()
            pins[f'geosite:test-{i}'] = digest
            (root / (digest + '.json')).write_bytes(raw)
            self.files[digest] = raw
        self.enterContext(patch.dict(lab.CATALOG['fixtures'].__globals__, catalog_pins=lambda: pins))
        self.install, self.guard, self.pick = Mock(), Mock(), Mock()
        self.open, self.exercise = Mock(), Mock()
        self.enterContext(patch.dict(lab.UPGRADE, install=self.install, guard=self.guard, version=lambda _: 42))
        self.enterContext(patch.dict(lab.CATALOG, open_catalog=self.open, exercise_all=self.exercise))
        self.enterContext(patch.dict(lab.CATALOG['SUBSCRIPTION'], pick_file=self.pick))
        self.shell = self.enterContext(patch.object(lab, 'shell', return_value=b''))
        self.enterContext(patch.dict(lab.check_store.__globals__, shell=self.shell))
        self.ui = self.enterContext(patch.object(lab, 'ui', side_effect=lambda target, *a, **kw: target))
        self.tap = self.enterContext(patch.object(lab, 'tap'))

    def test_requires_disposable_and_checks_last_digest_before_install(self):
        self.args.disposable = False
        with self.assertRaisesRegex(Failure, 'disposable'):
            lab.run(self.args)
        self.args.disposable = True
        (self.args.catalog / (next(reversed(self.files)) + '.json')).write_bytes(b'wrong')
        with self.assertRaisesRegex(Failure, 'Wrong SHA-256 for geosite:test-44'):
            lab.run(self.args)
        self.install.assert_not_called()
        self.shell.assert_not_called()

    def test_exact_utf8_bytes_and_size_limit_after_json_escaping(self):
        data = lab.bundle(self.files)
        self.assertIn('пример'.encode(), data)
        self.assertTrue(data.startswith(b'["velum-geo-v1","'))
        self.assertEqual([item.encode() for item in json.loads(data)[1:]], list(self.files.values()))
        key, raw = self.files.popitem()
        with self.assertRaisesRegex(Failure, '45 Geo files'):
            lab.bundle(self.files)
        self.files[key] = raw + b' ' * (2**21 - len(data))
        self.assertEqual(len(lab.bundle(self.files)), 2**21)
        self.files[key] += b' '
        with self.assertRaisesRegex(Failure, 'exceeds'):
            lab.bundle(self.files)

    def test_cancel_then_confirm_one_bundle_and_recheck_after_restart(self):
        staged, installed = {}, {}
        snapshots, reads = [], []

        def command(cmd, **kwargs):
            if cmd.startswith('cat >> '):
                staged[Path(cmd.split()[-1]).name] = kwargs['data']
            if cmd.startswith('rm -f '):
                staged.pop(Path(cmd.split()[2]).name)
            if cmd.startswith('run-as app.velum sh'):
                snapshots.append(len(installed))
                return b''.join((key + '.json\n').encode() for key in installed)
            if cmd.startswith('run-as app.velum cat'):
                reads.append(Path(cmd).stem)
                return installed[reads[-1]]
            if cmd == 'am force-stop app.velum':
                self.assertFalse(staged)
                self.assertEqual(installed, self.files)
                self.assertEqual(reads, list(self.files))
            self.assertNotIn('no_backup', cmd)
            return b''

        def tap(target):
            if target == 'Установить (45)':
                name = self.pick.call_args.args[0]
                header, *items = json.loads(staged[name])
                self.assertEqual(header, 'velum-geo-v1')
                for item in items:
                    raw = item.encode()
                    installed[hashlib.sha256(raw).hexdigest()] = raw

        self.shell.side_effect = command
        self.tap.side_effect = tap
        lab.run(self.args)
        self.install.assert_called_once_with(self.args.apk.resolve(), 42, replace=False)
        self.assertEqual(self.open.call_count, 2)
        self.assertEqual(self.pick.call_args_list, [self.pick.call_args] * 2)
        icon = call('Импорт геобаз из файла')
        self.assertEqual(self.tap.call_args_list, [icon, call('Отмена'), icon, call('Установить (45)')])
        self.ui.assert_any_call('Установлено из файла — 45 из 45.', timeout=180)
        self.assertEqual(snapshots, [0, 0, 45, 45])
        self.assertEqual(reads, list(self.files) * 2)
        self.shell.assert_any_call('am force-stop app.velum')
        self.exercise.assert_called_once_with()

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


if __name__ == '__main__':
    unittest.main()
