"""Offline checks for signed app scope. No emulator, SDK or network."""
from argparse import Namespace
from contextlib import nullcontext
import importlib.util
from pathlib import Path
from types import SimpleNamespace
import unittest
from unittest.mock import Mock, call, patch


spec = importlib.util.spec_from_file_location(
    'signed_scope', Path(__file__).resolve().parents[1] / 'test-android-signed-app-scope.py')
lab = importlib.util.module_from_spec(spec)
spec.loader.exec_module(lab)
Failure = lab.LAB['Failure']
DUAL = {(4, 45000), (6, 45001)}


class SignedScopeTest(unittest.TestCase):
    def setUp(self):
        for target in ('subprocess.Popen', 'socket.socket'):
            self.enterContext(patch(target, side_effect=AssertionError('Offline only')))
        self.enterContext(patch('builtins.print'))
        self.args = Namespace(disposable=True, preview=3, previous=Path('old.apk'),
                              apk=Path('new.apk'), scope_apk=Path(__file__), pcap=Path('fixture.pcap'),
                              require_ipv6_direct=True)
        self.e = e = Mock()
        self.server = SimpleNamespace(nonce=b'test', hits=[])
        self.enterContext(patch.dict(lab.PREP, guard=e.guard, system_ui=e.system, confirm=e.confirm,
                                     no_policy=e.no_policy, guest_links=e.links))
        self.enterContext(patch.dict(lab.SIGNED_VPN.SIGNED, candidate=e.candidate))
        e.candidate.return_value = (self.args.apk, 19002)
        self.enterContext(patch.dict(lab.SIGNED_VPN.UPGRADE, install=e.install, guard=e.installed))
        self.enterContext(patch.dict(lab.SIGNED_VPN.SUB, import_file=e.file))
        self.enterContext(patch.object(lab.SIGNED_VPN, 'configure_dns', e.dns))
        self.enterContext(patch.dict(lab.SIGNED_VPN.ROUTES, connection=e.connection))
        e.connection.side_effect = [(('123', 'tun0'), (1, 2)), (('123', 'tun0'), (2, 3))] * 3
        self.enterContext(patch.dict(lab.LAB, isolation=e.isolation, emulator=e.emulator,
                                     expect_tunnels=e.tunnels, active=e.active, adb=e.adb))
        e.adb.return_value = b'Success\n'
        self.enterContext(patch.dict(vars(lab), ui=e.ui, tap=e.tap, shell=e.shell))
        e.shell.return_value = b'package:app.velum.scopelab\npackage:app.velum\n'
        self.enterContext(patch.dict('os.environ', ANDROID_HOME='/sdk'))
        self.enterContext(patch('subprocess.check_output', e.badging))
        e.badging.return_value = (b"package: name='app.velum.scopelab' versionCode='1' versionName='1'\n"
                                  b"launchable-activity: name='app.velum.scopelab.ProbeActivity'\n")
        self.enterContext(patch.dict(lab.SCOPE, capture=e.capture, probe_uid=e.uid,
                                     control=e.control, find_probe=e.find))
        e.capture.return_value = nullcontext((self.server, None))
        e.uid.return_value = '10121'
        e.find.return_value = {'checked': 'true'}
        self.enterContext(patch.multiple(lab.vpn, http=self.http, shell=e.shell, active=e.active,
                                         wait_ui=e.ui, tap=e.tap))
        self.enterContext(patch.object(lab.SCOPE['probe'], 'check', e.probe))
        e.probe.side_effect = self.probe
        self.enterContext(patch.dict(lab.SCOPE['exercise'].__globals__,
                                     boundary=e.boundary, control=e.control))
        e.boundary.side_effect = [set(), DUAL, set(), DUAL, set()]

    def http(self, address, nonce):
        self.assertEqual(self.server.nonce, nonce)
        self.server.hits.append(address)

    def probe(self, nonce, expect, *, expected_uid):
        self.assertEqual((nonce, expected_uid), ('test', '10121'))
        if expect == 'allow':
            self.server.hits.extend(lab.SCOPE['BOTH'])
        return 45000, 45001

    def test_requires_fresh_lab_and_signed_candidate(self):
        self.args.disposable = False
        with self.assertRaises(Failure):
            lab.run(self.args)
        self.e.guard.assert_not_called()
        self.args.disposable = True
        self.e.candidate.side_effect = Failure('certificate mismatch')
        with self.assertRaisesRegex(Failure, 'certificate mismatch'):
            lab.run(self.args)
        self.e.guard.assert_called_once_with(disposable_local=True)
        self.e.capture.assert_not_called()
        self.e.install.assert_not_called()
        self.e.adb.assert_not_called()

    def test_signed_flow_both_uids_and_capture_windows(self):
        lab.run(self.args)
        e = self.e
        e.install.assert_called_once_with(self.args.apk, 19002, replace=False)
        e.adb.assert_called_once_with('install', '-t', '-R', str(Path(__file__).resolve()), timeout=120)
        events = [entry[0] for entry in e.mock_calls]
        self.assertLess(events.index('file'), events.index('installed'))
        self.assertLess(events.index('installed'), events.index('adb'))
        self.assertEqual([c.args[1] for c in e.confirm.call_args_list], ['OK', 'Allow'])
        self.assertEqual([c.args[1] for c in e.probe.call_args_list], ['deny', 'allow', 'deny', 'allow'])
        self.assertEqual(len(self.server.hits), 16)
        self.assertEqual(len({token for c in e.boundary.call_args_list[2:]
                              for token in c.kwargs['controls']}), 6)
        self.assertIn(call('Выбрано 1 из 128'), e.control.call_args_list)
        self.assertEqual(e.control.call_args, call('Все приложения'))
        e.tunnels.assert_called_with(0)
        for invocation in e.shell.call_args_list:
            self.assertNotRegex(invocation.args[0], 'run-as|pm grant|appops|settings put')

    def test_debug_flow_still_rejects_mismatched_saved_uid(self):
        self.e.shell.return_value = (b'{"mode":"except","identities":'
                                     b'{"app.velum.scopelab":"10122:fixture"}}')
        with self.assertRaisesRegex(lab.vpn.Failure, 'saved Android package policy'):
            lab.SCOPE['set_exclusion'](True, '10121')
        self.e.shell.assert_called_with('run-as app.velum cat no_backup/vpn-apps-v1.json')

    def test_wrong_probe_rejected_before_probe_install(self):
        self.e.badging.return_value = b"package: name='app.velum' versionCode='19002' "
        with self.assertRaisesRegex(Failure, 'Scope Lab APK'):
            lab.run(self.args)
        self.e.adb.assert_not_called()

    def test_unchecked_saved_row_stops_before_second_connection(self):
        self.e.find.return_value = {'checked': 'false'}
        with self.assertRaisesRegex(Failure, 'Saved exclusion'):
            lab.run(self.args)
        self.assertEqual(self.e.connection.call_count, 2)

    def test_strict_missing_ipv6_or_leak_fails(self):
        for direct, restored, message in [({(4, 45000)}, set(), 'IPv6 SYN during excluded'),
                                          (DUAL, {(6, 45001)}, 'SYN during restored')]:
            with self.subTest(message=message):
                self.server.hits.clear()
                self.e.connection.side_effect = [('vpn', (1, 2)), ('vpn', (2, 3))] * 3
                self.e.boundary.side_effect = [set(), DUAL, set(), direct, restored]
                with self.assertRaisesRegex(lab.vpn.Failure, message):
                    lab.run(self.args)

    def test_session_change_fails_and_disconnects(self):
        self.e.connection.side_effect = [('vpn', (1, 2)), ('other', (2, 3))]
        with self.assertRaisesRegex(Failure, 'VPN changed'):
            lab.run(self.args)
        self.assertEqual(self.e.ui.call_args, call('VPN выключен', 'Подключить VPN'))
        self.e.tunnels.assert_called_with(0)


if __name__ == '__main__':
    unittest.main()
