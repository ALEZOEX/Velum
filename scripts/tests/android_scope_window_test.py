"""Offline regression tests for attributing SYNs to an active VPN phase."""
from contextlib import redirect_stdout
import importlib.util
from io import StringIO
from pathlib import Path
import socket
import struct
from types import SimpleNamespace
import unittest
from unittest.mock import patch

spec = importlib.util.spec_from_file_location(
    'fixtures', Path(__file__).with_name('android_app_scope_test.py'))
fixtures = importlib.util.module_from_spec(spec)
spec.loader.exec_module(fixtures)
scope = fixtures.scope


def reply(token, port=19080):
    frame = fixtures.fixture(token)
    frame[26:34] = socket.inet_aton('10.0.2.2') + socket.inet_aton('10.0.2.16')
    frame[34:38] = struct.pack('!HH', port, 41000)
    return frame


class ScopeWindowTest(unittest.TestCase):
    def scenario(self, position='during', control_port=19080):
        server = SimpleNamespace(nonce=b'fixture', hits=[])
        frames = []

        def boundary(stream, **kwargs):
            capture = fixtures.pcap(*frames, reply(b'end-marker', 41001))
            frames.clear()
            return scope.read_phase(capture, b'end-marker', **kwargs)

        def http(address, nonce):
            self.assertEqual(nonce, server.nonce)
            server.hits.append(address)
            frames.append(reply(nonce, control_port))

        def probe(nonce, expect, *, expected_uid):
            if expect == 'allow':
                server.hits.extend(scope.BOTH)
            elif not server.hits or position == 'during':
                frames.extend([fixtures.fixture(), fixtures.fixture6()])
            return 45000, 45001

        def policy(exclude, uid):
            if exclude and position == 'before':
                frames.extend([fixtures.fixture(), fixtures.fixture6()])

        def disconnect(_):
            if len(server.hits) == 10 and position == 'after':
                frames.extend([fixtures.fixture(), fixtures.fixture6()])

        with patch('subprocess.Popen', side_effect=AssertionError('Offline only')), \
                patch.multiple(scope.vpn, http=http, shell=lambda *a, **k: None,
                               active=lambda _: None, wait_ui=lambda *a: None, tap=disconnect), \
                patch.object(scope.probe, 'check', probe), patch.object(scope, 'connect'), \
                patch.object(scope, 'boundary', boundary), patch.object(scope, 'set_exclusion', policy), \
                redirect_stdout(StringIO()):
            scope.exercise(server, None, '10121', require_ipv6_direct=True)

    def test_wifi_needs_both_inbound_controls_in_order(self):
        def wifi(token, direction=2):
            header = bytes([0x88, direction]) + bytes(24)
            return fixtures.RADIO + header + fixtures.SNAP + reply(token)[12:]

        start, end = wifi(b'opening'), wifi(b'closing')

        def read(*frames):
            capture = fixtures.pcap(*frames, fixtures.wifi(b'flush'), link=127)
            return scope.read_phase(capture, b'flush', controls=(b'opening', b'closing'))

        self.assertEqual(read(start, fixtures.wifi(), end), fixtures.V4)
        for frames in [(start,), (end, start), (wifi(b'opening', 1), end)]:
            with self.subTest(frames=frames), self.assertRaisesRegex(scope.vpn.Failure, 'control'):
                read(*frames)

    def test_syns_during_probe(self):
        self.scenario()

    def test_same_ports_outside_active_vpn_do_not_prove_exclusion(self):
        for position in ('before', 'after'):
            with self.subTest(position=position), self.assertRaisesRegex(scope.vpn.Failure, 'outside'):
                self.scenario(position)

    def test_wrong_socks_port_does_not_establish_capture_window(self):
        with self.assertRaisesRegex(scope.vpn.Failure, 'control'):
            self.scenario(control_port=19081)


if __name__ == '__main__':
    unittest.main()
