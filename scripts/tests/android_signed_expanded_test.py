"""Offline checks for the expanded Xray release probe, without an emulator."""
from argparse import Namespace
import importlib.util
import json
from pathlib import Path
import unittest
from unittest.mock import Mock, call, patch


spec = importlib.util.spec_from_file_location(
    'signed_expanded', Path(__file__).resolve().parents[1] / 'test-android-signed-expanded.py')
lab = importlib.util.module_from_spec(spec)
spec.loader.exec_module(lab)
Failure = lab.LAB['Failure']


class SignedExpandedTests(unittest.TestCase):
    def setUp(self):
        self.enterContext(patch('subprocess.Popen', side_effect=AssertionError('Offline only')))
        self.enterContext(patch('socket.socket', side_effect=AssertionError('No network')))
        self.enterContext(patch('builtins.print'))
        self.args = Namespace(disposable=True, preview=8, previous=Path('old.apk'), apk=Path('new.apk'))
        self.events = e = Mock()
        e.candidate.return_value = (self.args.apk, 19007)
        e.shell.return_value = b''
        self.enterContext(patch.dict(lab.GEO, candidate=e.candidate))
        self.enterContext(patch.dict(lab.UPGRADE, install=e.install, guard=e.guard, launch=e.launch))
        self.enterContext(patch.dict(lab.LAB, control_center=lambda node: (100, 360)))
        # run_path returns a copy. Patch the actual UI boundaries of each helper.
        for scope in (vars(lab), lab.SUB['import_file'].__globals__, lab.SIGNED['choose'].__globals__):
            self.enterContext(patch.dict(scope, ui=e.ui, shell=e.shell, tap=e.tap,
                                         control=e.control, pick_file=e.pick))

    def test_official_cli_accepts_numbered_preview(self):
        args = lab.expanded_parser().parse_args([
            '--disposable', '--previous', 'old.apk', '--apk', 'new.apk',
            '--official', '--preview', '9'])
        self.assertTrue(args.official)
        self.assertEqual(args.preview, 9)

    def test_requires_disposable_and_verified_candidate_before_install(self):
        self.args.disposable = False
        with self.assertRaisesRegex(Failure, 'disposable'):
            lab.run(self.args)
        self.assertFalse(self.events.mock_calls)
        self.args.disposable = True
        self.events.candidate.side_effect = lab.GEO['LAB']['Failure']('Signing certificate mismatch')
        with self.assertRaisesRegex(lab.GEO['LAB']['Failure'], 'certificate mismatch'):
            lab.run(self.args)
        self.assertEqual(self.events.mock_calls, [call.candidate(self.args)])

    def test_live_process_cannot_pass_as_restart(self):
        self.events.shell.return_value = b'123\n'
        with self.assertRaisesRegex(Failure, 'still running'):
            lab.run(self.args)
        self.events.launch.assert_not_called()

    def test_large_file_preserves_every_transport_and_auto_boundary(self):
        data = lab.fixture()
        self.assertGreater(len(data), 1024 * 1024)
        self.assertLessEqual(len(data), 8 * 1024 * 1024)
        self.assertEqual(data, lab.EXPANDED['responses']()[1][1])
        auto, *rows = json.loads(data)
        self.assertEqual(len(rows), 193)
        members = auto['outbounds']
        self.assertEqual(len(members), 191)
        for number, row in enumerate(rows, 1):
            proxy = row['outbounds'][0]
            stream = proxy['streamSettings']
            self.assertEqual(stream[stream['security'] + 'Settings']['serverName'],
                             f'front{number}.invalid')
            if number <= 191:
                tag = 'own' if number <= 4 else 'partner'
                self.assertEqual(members[number - 1], dict(proxy, tag=f'{tag}-{number:03}'))

    def test_local_import_selection_and_restart(self):
        lab.run(self.args)
        e = self.events
        e.install.assert_called_once_with(self.args.apk, 19007, replace=False)
        e.pick.assert_called_once()
        path = '/sdcard/Download/' + e.pick.call_args.args[0]
        timeline = iter(e.mock_calls)
        for expected in [
            call.candidate(self.args), call.install(self.args.apk, 19007, replace=False),
            call.shell(f'cat >> {path}', data=lab.fixture()), call.pick(e.pick.call_args.args[0]),
            call.ui('JSON Xray · новых профилей — 193 из 193', timeout=60),
            call.ui('Добавить только серверы', unique=True),
            call.ui('North001', 'Подключить VPN', unique=True, timeout=60),
            call.shell(f'rm -f {path} && test ! -e {path}'),
            call.ui('Профилей 1 из 193'),
            call.control('South190', 'SNI · front190.invalid', 'VLESS · XHTTP · TLS'),
            call.shell('am force-stop app.velum'), call.shell('pidof app.velum || true'),
            call.launch('South190'), call.ui('Профилей 1 из 193'),
            call.control('South192', 'SNI · front192.invalid', 'VLESS · XHTTP · TLS'),
            call.shell('am force-stop app.velum'), call.shell('pidof app.velum || true'),
            call.launch('South192'), call.ui('Профилей 1 из 193'),
            call.control('North193', 'SNI · front193.invalid', 'VLESS · TCP · REALITY'),
            call.ui('North193', 'Подключить VPN', unique=True), call.guard(installed=True),
        ]:
            self.assertIn(expected, timeline)
        self.assertFalse(any('run-as' in c.args[0] for c in e.shell.call_args_list))


if __name__ == '__main__':
    unittest.main()
