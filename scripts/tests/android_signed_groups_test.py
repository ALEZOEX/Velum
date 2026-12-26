"""Offline checks for the grouped Xray release probe, without an emulator."""
from argparse import Namespace
import importlib.util
from pathlib import Path
import unittest
from unittest.mock import Mock, call, patch


spec = importlib.util.spec_from_file_location(
    'signed_groups', Path(__file__).resolve().parents[1] / 'test-android-signed-groups.py')
lab = importlib.util.module_from_spec(spec)
spec.loader.exec_module(lab)
Failure = lab.LAB['Failure']


class SignedGroupsTests(unittest.TestCase):
    def setUp(self):
        self.enterContext(patch('subprocess.Popen', side_effect=AssertionError('Offline only')))
        self.enterContext(patch('socket.socket', side_effect=AssertionError('No network')))
        self.enterContext(patch('builtins.print'))
        self.args = Namespace(disposable=True, preview=True, previous=Path('old.apk'), apk=Path('new.apk'))
        self.events = e = Mock()
        e.candidate.return_value = (self.args.apk, 19000)
        e.shell.return_value = b''
        self.enterContext(patch.dict(lab.GEO, candidate=e.candidate))
        self.enterContext(patch.dict(lab.UPGRADE, install=e.install, guard=e.guard, launch=e.launch))
        self.enterContext(patch.dict(lab.LAB, control_center=lambda node: (100, 360)))
        # run_path returns a copy. Patch the actual UI boundaries of each helper.
        for scope in (vars(lab), lab.SUB['import_file'].__globals__, lab.SIGNED['choose'].__globals__):
            self.enterContext(patch.dict(scope, ui=e.ui, shell=e.shell, tap=e.tap,
                                         control=e.control, pick_file=e.pick))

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

    def test_documents_ui_then_both_transports_across_restart(self):
        lab.run(self.args)
        e = self.events
        e.install.assert_called_once_with(self.args.apk, 19000, replace=False)
        e.pick.assert_called_once()
        name = e.pick.call_args.args[0]
        path = '/sdcard/Download/' + name
        self.assertFalse(any('run-as' in c.args[0] for c in e.shell.call_args_list))
        timeline = iter(e.mock_calls)
        for expected in [
            call.candidate(self.args), call.install(self.args.apk, 19000, replace=False),
            call.shell(f'cat >> {path}', data=lab.GROUPS['fixture']()), call.pick(name),
            call.ui('JSON Xray · новых профилей — 188 из 188', timeout=60),
            call.ui('Group001 · TCP', 'Подключить VPN', unique=True, timeout=60),
            call.guard(installed=True), call.shell(f'rm -f {path} && test ! -e {path}'),
            call.shell('input text Group094%sxhttp.invalid && input keyevent ENTER'),
            call.ui('Профилей 1 из 188'),
            call.control('Group094 · XHTTP', 'SNI · xhttp.invalid', 'VLESS · XHTTP · TLS'),
            call.ui('Group094 · XHTTP', 'Подключить VPN', unique=True),
            call.guard(installed=True), call.shell('am force-stop app.velum'),
            call.shell('pidof app.velum || true'), call.launch('Group094 · XHTTP'),
            call.shell('input text Group001%stcp.invalid && input keyevent ENTER'),
            call.ui('Профилей 1 из 188'),
            call.control('Group001 · TCP', 'SNI · tcp.invalid', 'VLESS · TCP · REALITY'),
            call.ui('Group001 · TCP', 'Подключить VPN', unique=True),
            call.guard(installed=True),
        ]:
            self.assertIn(expected, timeline)


if __name__ == '__main__':
    unittest.main()
