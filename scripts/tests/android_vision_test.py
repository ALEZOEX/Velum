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


def screen(*rows):
    nodes = ''.join(f'<node package="app.velum" enabled="true" bounds="[40,{y}][680,{y + 120}]" '
                    f'content-desc="{name}"/>' for name, y in rows)
    return f'<hierarchy>{nodes}</hierarchy>'


class ServerListTest(unittest.TestCase):
    home = screen(('Отключить VPN', 320), ('Vision', 720), ('Серверы', 1100))
    lower = screen(('Сортировка', 200), ('VelumHY2', 400), ('VelumLab', 600), ('Vision', 800))
    top = screen(('Rejected', 500), ('VelumBackup', 700))

    def test_restored_list_returns_to_top_before_selecting_a_named_row(self):
        for name, target in [('Rejected', 560), ('VelumBackup', 760), ('VelumHY2', 460), ('Vision', 860)]:
            # Include a stale home frame while the Servers tab is opening.
            frames = iter([self.home, self.home, self.lower, self.top, self.lower])
            actions = []

            def shell(command):
                if command.startswith('uiautomator dump'):
                    return next(frames)
                actions.append(command)

            with self.subTest(name=name), patch.object(vpn, 'shell', shell), patch('time.sleep'):
                vpn.switch(name)
            expected = ['input tap 360 1160', 'input swipe 360 464 360 1160 400']
            if name in ('VelumHY2', 'Vision'):
                expected.append('input swipe 360 760 360 380 400')
            self.assertEqual(actions, [*expected, f'input tap 360 {target}'])

    def test_visible_rejected_row_needs_no_swipe(self):
        with patch.object(vpn, 'shell', side_effect=[self.home, b'', self.top, b'']) as shell:
            vpn.switch('Rejected')
        self.assertEqual(shell.call_args.args, ('input tap 360 560',))

    def test_missing_row_retries_once_and_reports_only_known_markers(self):
        lower = screen(('VelumLab&#10;private-secret', 600), ('Vision', 800),
                       ('https://private.invalid/', 940))
        with patch.object(vpn, 'shell', side_effect=[self.home, b'', lower, b'', lower]) as shell, \
                patch('time.monotonic', side_effect=[0, 1, 2, 3, 4, 33]), patch('time.sleep'), \
                self.assertRaises(vpn.Failure) as failure:
            vpn.switch('Rejected')
        actions = [call.args[0] for call in shell.call_args_list if call.args[0].startswith('input')]
        self.assertEqual(actions, ['input tap 360 1160', 'input swipe 360 464 360 1160 400'])
        self.assertIn("known=['VelumLab', 'Vision']", str(failure.exception))
        self.assertNotIn('private', str(failure.exception))

    def test_ambiguous_rejected_row_is_never_tapped(self):
        duplicate = screen(('Rejected', 300), ('Rejected', 500), ('VelumBackup', 700))
        with patch.object(vpn, 'shell', side_effect=[self.home, b'', duplicate]) as shell, \
                self.assertRaisesRegex(vpn.Failure, 'Ambiguous UI target'):
            vpn.switch('Rejected')
        self.assertEqual(shell.call_count, 3)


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
