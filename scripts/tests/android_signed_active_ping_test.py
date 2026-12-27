"""Offline checks for manual ping on a signed Android VPN, without ADB or sockets."""
from contextlib import nullcontext
import importlib.util
from io import BytesIO
import json
from pathlib import Path
import threading
import unittest
from unittest.mock import Mock, call, patch


spec = importlib.util.spec_from_file_location(
    'active_ping', Path(__file__).resolve().parents[1] / 'test-android-signed-active-ping.py')
lab = importlib.util.module_from_spec(spec)
spec.loader.exec_module(lab)
Failure = lab.LAB['Failure']


class ActivePingTest(unittest.TestCase):
    def setUp(self):
        for target in ('subprocess.Popen', 'socket.socket'):
            self.enterContext(patch(target, side_effect=AssertionError('Offline only')))
        self.enterContext(patch('builtins.print'))
        self.args = lab.SIGNED['SIGNED']['signed_parser']('test').parse_args(
            ['--disposable', '--previous', 'alpha5.apk', '--preview', '5', '--apk', 'candidate.apk'])
        self.e = e = Mock()
        self.server = server = lab.PingServer.__new__(lab.PingServer)
        server.server_address = ('192.0.2.37', 31012)
        server.nonce = b'fixture'
        server.events = []
        server.arrived = threading.Event()
        server.lock = threading.Lock()
        e.peer.return_value = nullcontext(server)
        e.candidate.return_value = (self.args.apk, 19004)
        self.enterContext(patch.dict(vars(lab), local_peer=e.peer, shell=e.shell, ui=e.ui, tap=e.tap))
        self.enterContext(patch.dict(lab.PREP, guard=e.guard, system_ui=e.system, confirm=e.confirm))
        self.enterContext(patch.dict(lab.SIGNED, candidate=e.candidate))
        self.enterContext(patch.dict(lab.UPGRADE, install=e.install, guard=e.installed))
        self.enterContext(patch.dict(lab.LAB, active=e.active, expect_tunnels=e.tunnels, http=e.http))
        self.enterContext(patch.dict(lab.SUB, import_file=e.file, app_screens=e.screens))
        self.enterContext(patch.dict(lab.ROUTES, connection=e.connection))
        e.connection.side_effect = [(('123', 'tun0'), (1, 2)), (('123', 'tun0'), (2, 3))]
        e.ui.side_effect = lambda name, *args, **kwargs: name
        e.tap.side_effect = lambda name: server.record('empty') if name == 'Пинг' else None
        e.screens.return_value = [[{'content-desc': 'VelumLab\nОтключить VPN\nТуннель запущен'},
                                   {'text': 'Пинг TCP · 1 мс'}]]

    def test_exact_extra_alias_only_for_active_ping_lab(self):
        peer = lab.PREP['PEER']
        normal = [('127.0.0.1', 8), ('::1', 128), ('2001:db8:aaaa::1', 128)]
        extra = [('192.0.2.37', 32)]
        for enabled, addresses, allowed in [
                (False, normal, True), (False, normal + extra, False), (True, normal, False),
                (True, normal + extra, True), (True, normal + [('192.0.2.37', 24)], False),
                (True, normal + extra + [('192.0.2.38', 32)], False)]:
            data = [{'local': host, 'prefixlen': size} for host, size in addresses]
            with self.subTest(addresses=addresses, enabled=enabled), patch(
                    'subprocess.check_output', return_value=json.dumps([{'addr_info': data}])):
                with nullcontext() if allowed else self.assertRaises(peer['Failure']):
                    peer['check_loopback'](active_ping=enabled)

    def test_guards_and_signature_precede_bind_and_install(self):
        self.args.disposable = False
        with self.assertRaises(Failure):
            lab.run(self.args)
        self.e.guard.assert_not_called()
        self.args.disposable = True
        self.e.guard.side_effect = Failure('outside')
        with self.assertRaisesRegex(Failure, 'outside'):
            lab.run(self.args)
        self.e.candidate.assert_not_called()
        self.e.guard.side_effect = None
        self.e.candidate.side_effect = Failure('signer')
        with self.assertRaisesRegex(Failure, 'signer'):
            lab.run(self.args)
        self.e.peer.assert_not_called()
        self.e.install.assert_not_called()

    def test_preview_five_traffic_on_both_sides_of_ping_and_disconnect(self):
        lab.run(self.args)
        e = self.e
        self.assertEqual(self.args.preview, 5)
        e.guard.assert_called_once_with(disposable_local=True, active_ping=True)
        e.candidate.assert_called_once_with(self.args)
        e.install.assert_called_once_with(self.args.apk, 19004, replace=False)
        e.file.assert_called_once_with(data=b'socks5://192.0.2.37:31012#VelumLab', first='VelumLab',
                                       preview='Ссылки · новых профилей — 1 из 1')
        self.assertEqual([c.args[1] for c in e.confirm.call_args_list], ['OK', 'Allow'])
        self.assertEqual([c for c in e.mock_calls if c[0] in ('http', 'tap')][-4:],
                         [call.http('198.51.100.10', b'fixture'), call.tap('Пинг'),
                          call.http('198.51.100.10', b'fixture'), call.tap('Отключить VPN')])
        e.tunnels.assert_called_once_with(0)
        self.assertEqual(e.installed.call_args_list, [call(installed=True)] * 2)

    def test_no_consent_no_ping(self):
        self.e.confirm.side_effect = Failure('consent')
        with self.assertRaisesRegex(Failure, 'consent'):
            lab.run(self.args)
        self.e.connection.assert_not_called()

    def test_success_label_alone_cannot_pass(self):
        self.e.tap.side_effect = None
        with patch.object(self.server.arrived, 'wait', return_value=False), \
                self.assertRaisesRegex(Failure, 'No direct connection'):
            lab.run(self.args)
        self.e.tunnels.assert_called_once_with(0)

    def test_changed_network_or_stalled_counters_fail_and_disconnect(self):
        for after in [(('124', 'tun0'), (2, 3)), (('123', 'tun0'), (1, 3))]:
            self.server.events.clear()
            self.e.connection.side_effect = [(('123', 'tun0'), (1, 2)), after]
            with self.assertRaisesRegex(Failure, 'VPN changed'):
                lab.run(self.args)
        self.assertEqual(self.e.tunnels.call_args_list, [call(0), call(0)])

    def test_reject_stale_duplicate_or_recursive_connection(self):
        self.e.connection.side_effect = None
        self.e.connection.return_value = (('123', 'tun0'), (1, 2))
        for events in [[], ['empty', 'empty'], ['empty', 'recursive']]:
            self.server.events.clear()
            if not events:
                self.server.record('empty')

            def tap(name):
                if name == 'Пинг':
                    for event in events:
                        self.server.record(event)

            self.e.tap.side_effect = tap
            with self.assertRaisesRegex(Failure, 'Unexpected direct'):
                lab.run(self.args)

    def test_active_card_and_latency_must_match_in_same_frame(self):
        for text in ['Пинг TCP · 0 мс', 'Пинг TCP · 2501 мс', 'Пинг TCP · <1 мс', 'Пинг TCP · 5 мс!']:
            self.e.screens.return_value = [[{'text': 'Пинг TCP · 12 мс'}],
                                           [{'text': 'VelumLab\nОтключить VPN\nТуннель запущен\n' + text}]]
            with self.assertRaisesRegex(Failure, 'latency'):
                lab.ping_result()

    def test_failure_reports_probe_state_and_peer_counts_without_profile_data(self):
        self.e.screens.return_value = [[
            {'text': 'private.invalid'},
            {'text': 'Не удалось измерить TCP до сервера'},
        ]]
        with self.assertRaises(Failure) as raised:
            lab.run(self.args)
        detail = str(raised.exception)
        self.assertIn('failed', detail)
        self.assertIn("'empty': 1", detail)
        self.assertNotIn('private.invalid', detail)
        self.e.tunnels.assert_called_once_with(0)

    def test_only_empty_eof_is_direct_and_socks_cannot_forward_to_self(self):
        handler = lab.PingPeer.__new__(lab.PingPeer)
        handler.server = self.server
        handler.client_address = ('192.0.2.37', 12345)

        def feed(data):
            handler.rfile = BytesIO(data)
            handler.wfile = BytesIO()
            with patch.object(lab.peer, 'isolated', return_value=True):
                handler.handle()
            return handler.wfile.getvalue()

        feed(b'GET /')
        feed(b'\x05')
        self.server.expect([])
        feed(b'')
        self.server.expect(['empty'])
        connect = b'\x05\x01\0\x05\x01\0\x01'
        response = feed(connect + bytes([192, 0, 2, 37]) + (31012).to_bytes(2, 'big'))
        self.assertEqual(response[:4], b'\x05\0\x05\x02')
        self.server.expect(['empty', 'recursive'])
        response = feed(connect + bytes([198, 51, 100, 10]) + (18080).to_bytes(2, 'big')
                        + b'GET / HTTP/1.1\r\n\r\n')
        self.assertTrue(response.endswith(b'\r\n\r\nfixture'))


if __name__ == '__main__':
    unittest.main()
