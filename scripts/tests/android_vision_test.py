#!/usr/bin/env python3
"""Offline tests for rejected Android profile changes. No ADB or sockets."""
import importlib.util
import ipaddress
import json
from pathlib import Path
import struct
import unittest
from unittest.mock import patch


def load(name):
    path = Path(__file__).resolve().parents[1] / f'test-android-{name}.py'
    spec = importlib.util.spec_from_file_location(name, path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


vpn = load('vpn')
server = load('transports')
QNAME = b'\x100123456789abCDEF\x06Vision\x04test\x00'


class VisionTest(unittest.TestCase):
    def test_only_vision_routes_udp_to_lab_dns(self):
        rules = server.server_config([], 30100, 30101, 30102)['route']['rules']
        self.assertEqual([rule for rule in rules if rule.get('network') == 'udp'], [
            dict(inbound=['vision'], network='udp', ip_cidr=['192.0.2.53/32'], port=53,
                 action='route', outbound='origin', override_address='127.0.0.1', override_port=30102)])
        self.assertEqual(rules[-1], {'action': 'reject'})

    def test_dns_echoes_question_omits_edns_and_disables_caching(self):
        header = struct.pack('!6H', 23, 0x0100, 1, 0, 0, 1)
        edns = bytes.fromhex('00 0029 1000 00000000 0000')
        for kind, address in [(1, vpn.IPV4), (28, vpn.IPV6)]:
            question = QNAME + struct.pack('!HH', kind, 1)
            raw = ipaddress.ip_address(address).packed
            expected = (struct.pack('!6H', 23, 0x8580, 1, 1, 0, 0) + question
                        + struct.pack('!HHHIH', 0xc00c, kind, 1, 0, len(raw)) + raw)
            self.assertEqual(server.vision_dns_reply(header + question + edns), expected)

    def test_dns_ignores_foreign_names_bad_questions_and_replies(self):
        request = struct.pack('!6H', 24, 0x0100, 1, 0, 0, 0) + QNAME + struct.pack('!HH', 1, 1)
        for data in (b'', request[:-1], request.replace(b'Vision', b'VelumX'),
                     request.replace(b'DEF', b'XYZ'), request[:-4] + struct.pack('!HH', 16, 1),
                     request[:-1] + b'\x02', server.vision_dns_reply(request)):
            self.assertIsNone(server.vision_dns_reply(data))

    def test_rejection_bracketed_by_fresh_vision_traffic(self):
        events = []
        with patch.object(vpn, 'switch', events.append), patch.object(vpn, 'active') as active, \
                patch.object(vpn, 'vision_state', return_value='same'), patch('builtins.print'), \
                patch.object(vpn.secrets, 'token_hex', side_effect=['a' * 16, 'b' * 16]), \
                patch.object(vpn, 'http', lambda host, nonce: events.append((host, nonce))):
            vpn.exercise_vision('fixture', b'vision')
        active.assert_called_with('Vision', 'Настройки сервера отклонены ядром.')
        numeric = [(vpn.IPV4, b'vision'), (vpn.IPV6, b'vision')]
        self.assertEqual(events, ['Vision', *numeric, ('a' * 16 + '.vision.test', b'vision'),
                                  'Rejected', *numeric, ('b' * 16 + '.vision.test', b'vision')])

    def test_different_selection_restart_request_or_vpn_fails(self):
        store = dict(selected=1, profiles=[dict(uri='rejected'), dict(uri='fixture')])
        session = dict(uri='fixture', settings={'ipv6': True})
        for selected, saved, network, tun in [
            (-1, session, '1', b'tun0'), (0, session, '1', b'tun0'),
            (1, dict(uri='rejected'), '1', b'tun0'), (1, dict(session, settings={}), '1', b'tun0'),
            (1, session, '2', b'tun0'), (1, session, '1', b'tun1')
        ]:
            reads = [store, session] * 2 + [dict(store, selected=selected), saved]
            with self.subTest(selected=selected, saved=saved, network=network, tun=tun), \
                    patch.object(vpn, 'shell', side_effect=[json.dumps(doc) for doc in reads]), \
                    patch.object(vpn, 'uplinks', side_effect=[{'VPN': '1'}] * 2 + [{'VPN': network}]), \
                    patch.object(vpn, 'tunnels', side_effect=[[b'tun0'], [b'tun0'], [tun]]), \
                    patch.object(vpn, 'switch'), patch.object(vpn, 'active'), patch.object(vpn, 'http'):
                with self.assertRaises(vpn.Failure):
                    vpn.exercise_vision('fixture', b'vision')


if __name__ == '__main__':
    unittest.main()
