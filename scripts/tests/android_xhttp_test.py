#!/usr/bin/env python3
"""Offline Android XHTTP runner checks. No sockets, ADB or emulator."""
import importlib.util
import json
from pathlib import Path
import tempfile
import unittest
from unittest.mock import call, patch


script = Path(__file__).resolve().parents[1] / 'test-android-vpn.py'
spec = importlib.util.spec_from_file_location('velum_android_vpn', script)
vpn = importlib.util.module_from_spec(spec)
spec.loader.exec_module(vpn)

URI = ('vless://00000000-0000-4000-8000-000000000001@10.0.2.2:19447?security=reality'
       '&type=xhttp&sni=localhost&mode=auto&fp=chrome&path=%2Fxhttp-test&sid=abcd&pbk=' + 'A' * 43)
NONCE = b'xhttp-only'
FLUTTER = {b'0100007F:CC01'}
BRIDGE = b'0100007F:C011'


class XHTTPRunnerTest(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.fixture = Path(tmp.name) / 'xhttp.json'
        self.write()

    def write(self, uri=URI, nonce=NONCE):
        self.fixture.write_text(json.dumps({'xhttp': uri, 'nonce': nonce.decode()}))

    def test_separate_fixture_preserves_socks_and_rejection_controls(self):
        ordinary, _, _ = vpn.profiles(None)
        payload, nonce, lab = vpn.profiles(None, xhttp=self.fixture)
        self.assertEqual(nonce, NONCE)
        self.assertIsNone(lab)
        self.assertEqual(json.loads(payload)['profiles'], json.loads(ordinary)['profiles'] +
                         [{'name': 'VelumXHTTP', 'uri': URI}])
        with self.assertRaises(vpn.Failure):
            vpn.profiles(self.fixture, xhttp=self.fixture)
        with self.assertRaises(vpn.Failure):
            vpn.profiles(None, hy2=True, xhttp=self.fixture)

    def test_reject_foreign_transport_invalid_reality_and_shared_response(self):
        for old, new in [('10.0.2.2', '127.0.0.1'), ('19447', '19444'), ('type=xhttp', 'type=tcp'),
                         ('reality', 'tls'), ('localhost', 'example.org'), ('auto', 'stream-up'),
                         ('mode=auto', 'mode=auto&mode=auto'), ('%2Fxhttp-test', '%2Fother'), ('chrome', 'other'),
                         ('abcd', 'abc'), ('pbk=', 'key=')]:
            with self.subTest(field=old), self.assertRaises(vpn.Failure):
                self.write(URI.replace(old, new))
                vpn.profiles(None, xhttp=self.fixture)
        self.write(nonce=vpn.NONCE)
        with self.assertRaises(vpn.Failure):
            vpn.profiles(None, xhttp=self.fixture)

    def test_only_velum_listeners_count(self):
        table = (b'sl local_address rem_address st tx_queue rx_queue tr tm->when retrnsmt uid\n'
                 b'0: 0100007F:C011 00000000:0000 0A 0:0 00:0 0 10123 0 42\n'
                 b'1: 0100007F:C012 00000000:0000 0A 0:0 00:0 0 10124 0 43\n'
                 b'2: 0100007F:C013 0100007F:C011 01 0:0 00:0 0 10123 0 44\n'
                 b'sl local_address remote_address st tx_queue rx_queue tr tm->when retrnsmt uid\n')
        with patch.object(vpn, 'shell', side_effect=[table, b'UNAVAILABLE']):
            self.assertEqual(vpn.app_listeners(b'10123'), {BRIDGE})
            self.assertIsNone(vpn.app_listeners(b'10123'))

    def test_xhttp_round_trip_closes_each_bridge_even_with_port_reuse(self):
        for last in (BRIDGE, b'0100007F:C022'):
            with self.subTest(port=last), patch.object(vpn, 'shell', return_value=b'10123'), \
                    patch.object(vpn, 'tunnels', return_value=[b'tun0']), \
                    patch.object(vpn, 'app_listeners', side_effect=[
                        FLUTTER, FLUTTER | {BRIDGE}, FLUTTER, FLUTTER | {last}, FLUTTER,
                    ]), patch.object(vpn, 'switch') as switch, patch.object(vpn, 'active'), \
                    patch.object(vpn, 'http') as http, patch('builtins.print'):
                uid, baseline = vpn.exercise_xhttp(NONCE)
                vpn.expect_bridge_closed(uid, baseline)
                self.assertEqual(switch.call_args_list,
                                 [call('VelumXHTTP'), call('VelumBackup'), call('VelumXHTTP')])
                self.assertEqual(http.call_args_list, [
                    call(address, nonce) for nonce in (NONCE, vpn.NONCE, NONCE)
                    for address in (vpn.IPV4, vpn.IPV6)
                ])

    def test_tunnel_replacement_or_wildcard_listener_fails(self):
        for tunnel, reason in [(b'tun1', 'TUN changed'), (b'tun0', '127.0.0.1')]:
            with patch.object(vpn, 'shell', return_value=b'10123'), \
                    patch.object(vpn, 'tunnels', side_effect=[[b'tun0'], [tunnel]]), \
                    patch.object(vpn, 'app_listeners', side_effect=[FLUTTER, FLUTTER | {b'00000000:CC02'}]), \
                    patch.object(vpn, 'switch'), patch.object(vpn, 'active'), patch.object(vpn, 'http'), \
                    self.assertRaisesRegex(vpn.Failure, reason):
                vpn.exercise_xhttp(NONCE)

    def test_bridge_leak_or_loss_of_visibility_fails(self):
        for table in (FLUTTER | {BRIDGE}, None):
            with patch.object(vpn, 'app_listeners', return_value=table), \
                    patch.object(vpn.time, 'monotonic', side_effect=[0, 10]), self.assertRaises(vpn.Failure):
                vpn.expect_bridge_closed(b'10123', FLUTTER)


if __name__ == '__main__':
    unittest.main()
