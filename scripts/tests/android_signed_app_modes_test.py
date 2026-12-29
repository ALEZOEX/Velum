"""Offline checks for app mode persistence and shell/app route inversion."""
from contextlib import nullcontext
from pathlib import Path
import runpy
from types import SimpleNamespace
import unittest
from unittest.mock import Mock, call, patch


lab = runpy.run_path(str(Path(__file__).resolve().parents[1] / 'test-android-signed-app-modes.py'))
Failure = lab['LAB']['Failure']
UID = '10121'
DUAL = {(4, 20123), (6, 20456)}


class AppModesTest(unittest.TestCase):
    def test_hosted_install_rejects_non_official_pair_before_using_adb(self):
        guard = Mock()
        with patch.dict(lab['PREP'], guard=guard):
            with self.assertRaisesRegex(Failure, 'official APK pair'):
                lab['guarded_input'](SimpleNamespace(disposable=True, hosted=True, official=False))
            guard.assert_not_called()

    def test_guest_and_apks_are_checked_in_order_for_both_lab_types(self):
        parser = lab['app_parser']('test')
        for hosted in (True, False):
            args = parser.parse_args([
                '--preview', '10', '--apk', 'new.apk', '--previous', 'previous.apk',
                '--disposable', '--official', '--scope-apk', 'test.apk', '--pcap', 'wifi.pcap',
                *(['--hosted'] if hosted else []),
            ])
            checks = Mock()
            with patch.dict(lab['PREP'], guard=checks.guard), \
                    patch.dict(lab['SIGNED_VPN'].SIGNED, candidate=checks.candidate):
                lab['guarded_input'](args)
            self.assertEqual(checks.mock_calls, [
                call.guard(disposable_local=not hosted), call.candidate(args),
            ])

    def setUp(self):
        for target in ('subprocess.Popen', 'socket.socket'):
            self.enterContext(patch(target, side_effect=AssertionError('Offline only')))
        self.enterContext(patch('builtins.print'))
        self.e = e = Mock()
        self.server = SimpleNamespace(hits=[], nonce=b'original')
        self.enterContext(patch.dict(lab['only_selected'].__globals__, shell=e.shell, tap=e.tap, ui=e.ui))
        self.enterContext(patch.dict(lab['APP'], check_guest=e.check, session=e.initial))
        self.enterContext(patch.dict(lab['LAB'], active=e.active))
        self.enterContext(patch.dict(lab['SIGNED_VPN'].ROUTES, connection=e.connection))
        e.connection.side_effect = [(1, (5, 6)), (1, (6, 7))]
        self.enterContext(patch.dict(lab['SCOPE'], boundary=e.boundary, control=e.control,
                                     find_probe=e.find, exercise=e.exercise))
        self.enterContext(patch.object(lab['SCOPE']['probe'], 'check', e.probe))
        e.probe.side_effect = self.probe
        e.boundary.return_value = DUAL
        self.enterContext(patch.dict(lab['only_selected'].__globals__,
                                     shell_probe=lambda uid: nullcontext('/lab/probe.dex')))
        e.shell.side_effect = self.shell

    def probe(self, nonce, expect, *, expected_uid):
        self.assertEqual((nonce.encode(), expect, expected_uid), (self.server.nonce, 'allow', UID))
        self.server.hits.extend(lab['SCOPE']['BOTH'])
        return 42000, 42001

    def shell(self, command, **kwargs):
        if command == 'id -u':
            return b'2000'
        if command.startswith('CLASSPATH='):
            return b'uid=2000 v4=NO_CONNECT:20123 v6=NO_CONNECT:20456'
        return b''

    def delivery(self, app_direct, *, wrong_peer=False):
        hits = []
        both = lab['SCOPE']['BOTH']

        def direct_peers(answer):
            self.direct = answer
            return nullcontext(hits)

        def receive(address, answer):
            peer = self.server.hits if answer == self.server.nonce else hits
            if peer is hits:
                self.assertEqual(self.direct, answer)
                if wrong_peer:
                    peer = self.server.hits
            peer.append(address)

        def app(answer, expect, *, expected_uid):
            self.assertEqual((expect, expected_uid), ('allow', UID))
            for target in both:
                receive(target, answer.encode())
            return 20123, 20456

        self.e.probe.side_effect = app
        with patch.dict(lab['verify_delivery'].__globals__, direct_peers=direct_peers), \
                patch.object(lab['vpn'], 'http', side_effect=receive):
            lab['verify_delivery'](self.server, None, UID, app_direct=app_direct)
        controls = self.e.boundary.call_args.kwargs['controls']
        self.assertEqual(len(set((*controls, self.direct))), 3)
        self.assertEqual((hits, self.server.hits), (both, both * 2))
        self.assertEqual(self.e.probe.call_count, 1 if app_direct else 2)

    def test_delivery_matches_app_sockets_and_distinct_receivers(self):
        self.delivery(True)

    def test_delivery_checks_direct_shell_with_app_as_control(self):
        self.delivery(False)

    def test_delivery_rejects_correct_syn_with_wrong_receiver(self):
        with self.assertRaisesRegex(Failure, 'Wrong direct or proxy receiver'):
            self.delivery(True, wrong_peer=True)

    def test_delivery_rejects_missing_ipv6(self):
        self.e.boundary.return_value = {(4, 20123)}
        with self.assertRaisesRegex(Failure, 'one direct TCP connection per family'):
            self.delivery(False)

    def test_delivery_rejects_unrelated_app_socket(self):
        self.e.boundary.return_value = {(4, 12345), (6, 20456)}
        with self.assertRaisesRegex(Failure, 'Wrong direct app sockets'):
            self.delivery(True)

    def test_only_requires_fresh_control_replies_and_matching_ports(self):
        lab['only_selected'](self.server, None, UID, True)
        start, end = self.e.boundary.call_args.kwargs['controls']
        self.assertNotEqual(start, end)
        self.assertEqual(end, self.server.nonce)
        commands = [c.args[0] for c in self.e.shell.call_args_list if c.args[0].startswith('CLASSPATH=')]
        self.assertEqual(commands, ['CLASSPATH=/lab/probe.dex app_process / app.velum.scopelab.ShellProbe'])
        self.assertEqual(self.e.check.call_args_list, [call(UID)] * 2)

    def test_missing_ipv6_fails_strict(self):
        self.e.boundary.return_value = {(4, 20123)}
        with self.assertRaisesRegex(Failure, 'IPv6'):
            lab['only_selected'](self.server, None, UID, True)

    def test_missing_ipv6_permitted_when_optional(self):
        self.e.boundary.return_value = {(4, 20123)}
        lab['only_selected'](self.server, None, UID, False)

    def test_wrong_port_rejected(self):
        self.e.boundary.return_value = DUAL | {(4, 42000)}
        with self.assertRaisesRegex(Failure, 'shell SYN'):
            lab['only_selected'](self.server, None, UID, False)

    def test_successful_shell_connect_fails_before_capture_and_disconnects(self):
        self.e.shell.side_effect = lambda cmd, **kw: (b'uid=2000 v4=OK:20123 v6=NO_CONNECT:20456'
                                                       if cmd.startswith('CLASSPATH=') else self.shell(cmd))
        with self.assertRaisesRegex(lab['vpn'].Failure, 'Expected deny'):
            lab['only_selected'](self.server, None, UID, False)
        self.e.boundary.assert_not_called()
        self.e.ui.assert_any_call('Отключить VPN', 'VelumLab', unique=True)

    def test_shell_uid_is_validated_even_if_ports_match(self):
        self.e.shell.side_effect = lambda cmd, **kw: self.shell(cmd).replace(b'uid=2000 ', b'uid=10001 ')
        with self.assertRaisesRegex(Failure, 'probe UID'):
            lab['only_selected'](self.server, None, UID, True)
        self.e.boundary.assert_not_called()

    def test_shell_socks_hit_rejected(self):
        def leak(command, **kwargs):
            if command.startswith('CLASSPATH='):
                self.server.hits.append(lab['vpn'].IPV4)
            return self.shell(command, **kwargs)

        self.e.shell.side_effect = leak
        with self.assertRaisesRegex(Failure, 'SOCKS'):
            lab['only_selected'](self.server, None, UID, True)

    def test_new_tunnel_rejected_and_disconnected(self):
        self.e.connection.side_effect = [(1, (5, 6)), (2, (6, 7))]
        with self.assertRaisesRegex(Failure, 'VPN changed'):
            lab['only_selected'](self.server, None, UID, True)
        self.e.ui.assert_any_call('Отключить VPN', 'VelumLab', unique=True)
        self.assertEqual(self.e.check.call_count, 2)

    def test_saved_choice_must_survive_force_stop(self):
        self.e.find.side_effect = [{'checked': 'false'}, {'checked': 'false'}]
        with self.assertRaisesRegex(Failure, 'lost after restart'):
            lab['change_mode'](lab['ALL'], lab['ONLY'], UID)
        self.e.shell.assert_any_call('am force-stop app.velum')
        self.e.shell.assert_any_call(lab['START'], timeout=45)

    def test_all_phases_and_cleanup(self):
        def drive(server, stream, uid, *, session, require_ipv6_direct):
            self.assertTrue(require_ipv6_direct)
            for phase in ('initial', 'excluded', 'restored'):
                with session(phase, uid):
                    pass

        self.e.exercise.side_effect = drive
        self.e.initial.return_value = nullcontext()
        self.e.boundary.side_effect = [DUAL, set()]
        self.e.connection.side_effect = [(1, (5, 6)), (1, (6, 7))] * 3
        self.e.find.side_effect = [{'checked': flag} for flag in ('false', 'true') * 2]
        lab['exercise'](self.server, None, UID, True)
        self.assertEqual(self.e.shell.call_args_list.count(call('am force-stop app.velum')), 4)
        self.assertEqual(self.e.find.call_count, 4)
        self.e.initial.assert_called_once_with('initial', UID)


if __name__ == '__main__':
    unittest.main()
