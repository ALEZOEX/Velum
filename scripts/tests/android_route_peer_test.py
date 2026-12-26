"""Offline route peer tests. Run inside unshare -Urn with lo up for socket tests."""
from collections import Counter
from io import BytesIO
import ipaddress
from pathlib import Path
import runpy
import socket
import struct
import unittest
from unittest.mock import Mock, patch


lab = runpy.run_path(str(Path(__file__).resolve().parents[1] / 'test-android-route-peer.py'))
peer = lab['peer']
route_peer = lab['route_peer']
datagram = lab['datagram']
DNS = b'\0\0\0\x01\xc0\0\x02\x35\0\x35'
TARGETS = (
    ('198.51.100.10', b'\x01\xc6\x33\x64\x0a'),
    ('2001:db8::10', b'\x04' + socket.inet_pton(socket.AF_INET6, '2001:db8::10')),
    ('route.test', b'\x03\x0bRoUtE.test.'),
)


def question(kind=1, name=b'\x05route\x04test\0'):
    return (DNS + struct.pack('!6H', 123, 0x100, 1, 0, 0, 1) + name + struct.pack('!HH', kind, 1)
            + struct.pack('!BHHIH', 0, 41, 1232, 0, 0))


class RoutePeerTests(unittest.TestCase):
    def test_isolation_before_bind(self):
        with patch.object(peer, 'isolated', return_value=False), patch.object(socket, 'socket') as bind:
            with self.assertRaises(RuntimeError), route_peer():
                self.fail('unexpected listener')
            bind.assert_not_called()

    def test_dns_records_case_and_edns(self):
        for number, (domain, name) in enumerate((
            ('route.test', b'\x05RoUtE\x04test\0'),
            ('sub.route.test', b'\x03sub\x05route\x04test\0'),
            ('other.test', b'\x05other\x04test\0'),
        ), 11):
            for kind, label, address in [(1, 'A', f'198.51.100.{number}'),
                                         (28, 'AAAA', f'2001:db8::{number}')]:
                key, response = datagram(question(kind, name))
                self.assertEqual(key, (label, domain))
                packed = ipaddress.ip_address(address).packed
                self.assertEqual(response, DNS + struct.pack('!6H', 123, 0x8580, 1, 1, 0, 0)
                                 + name + struct.pack('!HH', kind, 1)
                                 + struct.pack('!HHHIH', 0xc00c, kind, 1, 30, len(packed)) + packed)

    def test_geo_replies_require_opt_in_and_use_documentation_addresses(self):
        name = b'\x05store\x09epicgames\x03com\0'
        geo = runpy.run_path(lab['__file__'])
        self.assertIsNone(geo['datagram'](question(name=name)))
        geo['enable_geo']()
        for kind, address in [(1, '198.51.100.14'), (28, '2001:db8::14')]:
            key, reply = geo['datagram'](question(kind, name))
            self.assertEqual(key[1], 'store.epicgames.com')
            self.assertTrue(reply.endswith(ipaddress.ip_address(address).packed))
        self.assertIsNone(geo['datagram'](question(name=name.replace(b'store', b'other'))))

    def test_geoip_only_echoes_opted_in_tcp_metadata(self):
        geo = runpy.run_path(lab['__file__'])
        handler = object.__new__(geo['RoutePeer'])
        handler.client_address = (peer.HOST, 12345)
        allowed_ips = {'2.16.21.17', '2.16.22.17', '2001:470:5:5c::17', '2001:470:5:5d::17'}
        for enabled in (False, True):
            if enabled:
                geo['enable_geo']()
            for address in allowed_ips | {'2.16.21.18', '2001:470:5:5c::18'}:
                ip = ipaddress.ip_address(address)
                target = (b'\x01' if ip.version == 4 else b'\x04') + ip.packed
                for port in (18080, 18081):
                    dest = target + struct.pack('!H', port)
                    self.assertIsNone(geo['datagram'](b'\0\0\0' + dest + b'line\n'))
                    handler.rfile = BytesIO(b'\x05\x01\0\x05\x01\0' + dest + b'line\n')
                    handler.wfile = BytesIO()
                    handler.server = Mock()
                    with (patch.object(geo['peer'], 'isolated', return_value=True),
                          patch.object(socket, 'socket') as dial):
                        handler.handle()
                        dial.assert_not_called()
                    allowed = enabled and port == 18080 and address in allowed_ips
                    self.assertEqual(handler.wfile.getvalue()[3], 0 if allowed else 2)
                    self.assertEqual(handler.wfile.getvalue()[12:], b'line\n' if allowed else b'')
                    if allowed:
                        handler.server.record.assert_called_once_with(('TCP', address, port))
                    else:
                        handler.server.record.assert_not_called()

    def test_udp_allowlist_and_malformed_requests(self):
        for host, address in TARGETS:
            packet = b'\0\0\0' + address + struct.pack('!H', 18080) + b'probe'
            self.assertEqual(datagram(packet), (('UDP', host, 18080), packet))
            self.assertIsNone(datagram(packet.replace(b'probe', bytes(4097))))
        for bad in (question(15), question(name=b'\x03bad\x04test\0'), question()[:25],
                    question().replace(DNS, DNS[:-1] + b'6'), question().replace(DNS, b'\0\0\1' + DNS[3:]),
                    packet.replace(b'RoUtE', b'wrong'),
                    packet.replace(struct.pack('!H', 18080), struct.pack('!H', 18081)),
                    b'\0\0\0\3\1\xff', b'\0\0\0\4', b'\0\0\0\x01\x7f\0\0\1\x46\xa0probe'):
            self.assertIsNone(datagram(bad))


@unittest.skipUnless(peer.isolated(), 'requires a loopback-only private network namespace')
class RoutePeerSocketTests(unittest.TestCase):
    def test_connect_echo_refusal_and_snapshot(self):
        with route_peer() as snapshot:
            expected = Counter()
            before = snapshot()
            for host, target in TARGETS:
                for port, message in [(18080, b'line\n'), (18081, b'GET /abc HTTP/1.1\r\nHost: route.test\r\n\r\n')]:
                    with socket.create_connection(peer.SOCKS, timeout=2) as connection:
                        peer.negotiate(connection, 1, target, port)
                        expected['TCP', host, port] += 1
                        self.assertEqual(snapshot(), expected)
                        connection.sendall(message)
                        with connection.makefile('rb') as stream:
                            self.assertEqual(stream.read(), message)
            for target, port in [(TARGETS[0][1], 80), (b'\x03\x08bad.test', 18080)]:
                with socket.create_connection(peer.SOCKS, timeout=2) as connection:
                    peer.negotiate(connection, 1, target, port, expected=2)
            self.assertFalse(before)
            self.assertEqual(snapshot(), expected)

    def test_context_closes_active_relay_and_resets_counters(self):
        with socket.socket() as control:
            control.settimeout(2)
            with route_peer() as snapshot:
                control.connect(peer.SOCKS)
                _, port = peer.negotiate(control, 3, b'\x01' + bytes(4), 0)
                with socket.socket(type=socket.SOCK_DGRAM) as udp:
                    udp.settimeout(2)
                    udp.sendto(question(), (peer.HOST, port))
                    self.assertTrue(udp.recv(512))
                    self.assertEqual(snapshot()['A', 'route.test'], 1)
            self.assertEqual(control.recv(1), b'')
            with socket.socket(type=socket.SOCK_DGRAM) as released:
                released.bind((peer.HOST, port))
        with route_peer() as snapshot:
            self.assertFalse(snapshot())

    def test_associate_dns_and_echo(self):
        with route_peer() as snapshot, socket.create_connection(peer.SOCKS, timeout=2) as control, \
                socket.socket(type=socket.SOCK_DGRAM) as udp:
            alias, port = peer.negotiate(control, 3, b'\x01' + bytes(4), 0)
            self.assertEqual(alias, '10.0.2.2')
            udp.connect(('127.0.0.1', port))
            udp.settimeout(2)
            expected = Counter()
            udp.send(question(15))
            for kind, label in [(1, 'A'), (28, 'AAAA')]:
                udp.send(question(kind))
                self.assertEqual(udp.recv(512), datagram(question(kind))[1])
                expected[label, 'route.test'] += 1
            for host, target in TARGETS:
                packet = b'\0\0\0' + target + struct.pack('!H', 18080) + b'probe'
                udp.send(packet)
                self.assertEqual(udp.recv(512), packet)
                expected['UDP', host, 18080] += 1
            self.assertEqual(snapshot(), expected)


if __name__ == '__main__':
    unittest.main()
