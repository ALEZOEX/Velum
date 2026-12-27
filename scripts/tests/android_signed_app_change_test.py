"""Offline checks for the signed Android stale package scenario."""
from argparse import Namespace
from contextlib import nullcontext
import importlib.util
from pathlib import Path
from types import SimpleNamespace
import unittest
from unittest.mock import Mock, call, patch


spec = importlib.util.spec_from_file_location(
    'change', Path(__file__).resolve().parents[1] / 'test-android-signed-app-change.py')
lab = importlib.util.module_from_spec(spec)
spec.loader.exec_module(lab)
Failure = lab.LAB['Failure']
DUAL = {(4, 42000), (6, 42001)}


class AppChangeTest(unittest.TestCase):
    def setUp(self):
        for target in ('subprocess.Popen', 'socket.socket'):
            self.enterContext(patch(target, side_effect=AssertionError('Offline only')))
        self.enterContext(patch('builtins.print'))
        self.args = Namespace(disposable=True, apk=Path('candidate.apk'), scope_apk=Path(__file__),
                              pcap=Path('live.pcap'), require_ipv6_direct=True)
        self.server = SimpleNamespace(hits=[])
        self.e = e = Mock()
        self.enterContext(patch.dict(vars(lab), shell=e.shell, ui=e.ui, tap=e.tap))
        self.enterContext(patch.dict(lab.PREP, guard=e.private))
        self.enterContext(patch.dict(lab.SIGNED.SIGNED, candidate=e.candidate))
        self.enterContext(patch.dict(lab.SIGNED.SUB, import_file=e.file))
        self.enterContext(patch.dict(lab.SIGNED.UPGRADE, install=e.install, guard=e.alone))
        self.enterContext(patch.object(lab.SIGNED, 'configure_dns', e.dns))
        self.enterContext(patch.dict(lab.SIGNED.ROUTES, connection=e.connection))
        self.enterContext(patch.dict(lab.LAB, active=e.active, tunnels=e.tunnels, adb=e.adb))
        self.enterContext(patch.dict(lab.APP, install_probe=e.install_probe, session=e.session,
                                     check_guest=e.check_guest))
        self.enterContext(patch.dict(lab.SCOPE, capture=e.capture, boundary=e.boundary,
                                     control=e.control))
        self.enterContext(patch.object(lab.SCOPE['probe'], 'check', e.probe))
        self.enterContext(patch.object(lab.vpn, 'http', e.http))
        e.candidate.return_value = (self.args.apk, 19002)
        e.capture.return_value = nullcontext((self.server, None))
        e.session.side_effect = lambda phase, uid: nullcontext()
        e.install_probe.side_effect = ['10121', '10122']
        e.tunnels.return_value = []
        e.adb.return_value = b'Success\n'
        e.ui.return_value = {'enabled': 'false'}
        e.connection.side_effect = [('vpn', (5, 6)), ('vpn', (7, 9))]
        e.http.side_effect = self.http
        e.probe.side_effect = self.probe
        e.boundary.side_effect = [set(), set(), DUAL, set(), set()]

    def http(self, address, nonce):
        self.assertEqual(self.server.nonce, nonce)
        self.server.hits.append(address)

    def probe(self, nonce, expect, *, expected_uid):
        self.assertEqual(nonce.encode(), self.server.nonce)
        if expect == 'allow':
            self.server.hits.extend(lab.SCOPE['BOTH'])
        return 42000, 42001

    def test_explicit_recovery_precedes_reinstall(self):
        lab.run(self.args)
        e = self.e
        e.private.assert_called_once_with(disposable_local=True)
        e.install.assert_called_once_with(self.args.apk, 19002, replace=False)
        self.assertEqual(e.session.call_args_list, [call('initial', '10121'), call('excluded', '10121')])
        e.adb.assert_called_once_with('uninstall', 'app.velum.scopelab', timeout=45)
        self.assertEqual([(c.args[1], c.kwargs['expected_uid']) for c in e.probe.call_args_list],
                         [('allow', '10121'), ('deny', '10121'), ('allow', '10122')])
        self.assertEqual(len({c.args[0] for c in e.probe.call_args_list}), 3)
        calls = e.mock_calls
        removed = calls.index(call.adb('uninstall', 'app.velum.scopelab', timeout=45))
        retried = calls.index(call.ui('Подключить VPN', 'VPN выключен', 'VelumLab', unique=True))
        error = calls.index(call.ui('Ошибка подключения', lab.HINT, 'Подключить VPN', lab.ERROR))
        invalid = calls.index(call.ui('Сохранить', lab.INVALID, unique=True))
        saved = calls.index(call.ui('Сохранить', unique=True))
        reopened = calls.index(call.control('Все приложения'), saved)
        reinstall = calls.index(call.install_probe(Path(__file__).resolve()), removed)
        self.assertTrue(removed < retried < error < invalid < saved < reopened < reinstall)
        self.assertIn(call.alone(installed=True), calls[removed:retried])
        self.assertIn(call.alone(installed=True), calls[error:invalid])
        self.assertIn(call.alone(installed=True), calls[reopened:reinstall])
        e.check_guest.assert_called_with('10122')
        self.assertEqual(len(self.server.hits), 10)
        self.assertEqual(len({token for c in e.boundary.call_args_list
                              for token in c.kwargs.get('controls', ())}), 6)

    def test_unsigned_candidate_never_installed(self):
        self.e.candidate.side_effect = Failure('certificate mismatch')
        with self.assertRaisesRegex(Failure, 'certificate mismatch'):
            lab.run(self.args)
        self.e.install.assert_not_called()
        self.e.adb.assert_not_called()

    def test_no_removal_with_changed_guest(self):
        self.e.check_guest.side_effect = Failure('UID changed')
        with self.assertRaisesRegex(Failure, 'UID changed'):
            lab.run(self.args)
        self.e.adb.assert_not_called()

    def test_no_removal_with_tunnel(self):
        self.e.tunnels.return_value = [b'tun0']
        with self.assertRaisesRegex(Failure, 'TUN before'):
            lab.run(self.args)
        self.e.adb.assert_not_called()

    def test_unconfirmed_removal_stops(self):
        self.e.adb.return_value = b'Failure\n'
        with self.assertRaisesRegex(Failure, 'removal'):
            lab.run(self.args)
        self.e.control.assert_not_called()

    def test_rejected_connection_with_live_vpn_fails(self):
        self.e.alone.side_effect = [None, None, Failure('VPN still active')]
        with self.assertRaisesRegex(Failure, 'VPN still active'):
            lab.run(self.args)
        self.e.control.assert_not_called()

    def test_no_automatic_fallback(self):
        self.e.ui.return_value = {'enabled': 'true'}
        with self.assertRaisesRegex(Failure, 'without a new choice'):
            lab.run(self.args)
        self.assertEqual(self.e.install_probe.call_count, 1)

    def test_unexpected_direct_syn_on_rejection(self):
        self.e.boundary.side_effect = [set(), set(), DUAL, {(4, 42000)}]
        with self.assertRaisesRegex(Failure, 'during rejected'):
            lab.run(self.args)
        self.e.control.assert_not_called()

    def test_missing_direct_control(self):
        self.e.boundary.side_effect = [set(), set(), {(4, 42000)}]
        with self.assertRaisesRegex(Failure, 'IPv6 SYN'):
            lab.run(self.args)
        self.e.adb.assert_not_called()

    def test_shell_only_recovery_fails_and_disconnects(self):
        self.e.probe.side_effect = lambda *a, **kw: (
            (42000, 42001) if kw['expected_uid'] == '10122' else self.probe(*a, **kw))
        with self.assertRaisesRegex(Failure, 'SOCKS probe traffic'):
            lab.run(self.args)
        self.e.ui.assert_called_with('VPN выключен', 'Подключить VPN')
        self.e.check_guest.assert_called_with('10122')

    def test_stalled_tun_counter_fails(self):
        self.e.connection.side_effect = [('vpn', (5, 6)), ('vpn', (7, 6))]
        with self.assertRaisesRegex(Failure, 'TUN counters'):
            lab.run(self.args)

    def test_recovery_with_simultaneous_leak_fails(self):
        self.e.boundary.side_effect = [set(), set(), DUAL, set(), {(6, 42001)}]
        with self.assertRaisesRegex(Failure, 'after recovery'):
            lab.run(self.args)


if __name__ == '__main__':
    unittest.main()
