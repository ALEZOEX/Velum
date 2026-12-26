"""Offline checks for overlapping DNS on the signed Android VPN, without ADB or sockets."""
from argparse import Namespace
import importlib.util
from pathlib import Path
import unittest
from unittest.mock import MagicMock, Mock, patch


spec = importlib.util.spec_from_file_location(
    'signed_dns', Path(__file__).resolve().parents[1] / 'test-android-signed-dns-overlap.py')
lab = importlib.util.module_from_spec(spec)
spec.loader.exec_module(lab)
Failure = lab.LAB['Failure']


class OverlapTest(unittest.TestCase):
    def setUp(self):
        for target in ('subprocess.Popen', 'socket.socket'):
            self.enterContext(patch(target, side_effect=AssertionError('Offline only')))
        self.witness = lab.Witness()
        self.association = object()
        self.source = ('127.0.0.1', 12345)

    def send(self, name, when, ident, association=None, source=None):
        data = ident + lab.ROUTES['dns_query'](name, 1)[2:]
        return self.witness.receive(association or self.association, source or self.source,
                                    lab.peer.DNS_HEADER + data, when)

    def exchange(self, command, *, data, timeout):
        self.assertEqual(command, lab.ROUTES['CLIENT'])
        self.assertGreater(timeout, 17)
        a, b = data[1:1+data[0]], data[2+data[0]:]
        self.assertEqual(len(b), data[1+data[0]])
        self.assertEqual(a[2:], lab.ROUTES['dns_query'](lab.A, 1)[2:])
        self.assertEqual(b[2:], lab.ROUTES['dns_query'](lab.B, 1)[2:])
        self.assertIsNone(self.send(lab.A, 20, b'aa'))
        release, packet = self.send(lab.B, 25, b'bb')
        self.assertGreater(release, 31)
        self.assertLess(release, 35)
        self.assertTrue(packet.startswith(lab.peer.DNS_HEADER + b'bb'))
        self.witness.sent = release
        return b'DATA\n' + b[:2] + packet[len(lab.peer.DNS_HEADER)+2:]

    def test_signed_probe_callback_validates_guest_dns_reply(self):
        args = Namespace(disposable=True)

        def probe(options, *, source, peer_factory, traffic):
            self.assertIs(options, args)
            self.assertIs(source, lab.SOURCE)
            self.assertIs(peer_factory, lab.resolver)
            traffic(self.witness)
            return 19000

        with patch.dict(lab.VPN, run_probe=probe), patch.object(lab, 'shell', self.exchange), \
                patch('builtins.print') as output:
            lab.run(args)
            output.assert_called_once()

    def test_wrong_address_rejected_even_with_peer_witness(self):
        def wrong(*args, **kwargs):
            return self.exchange(*args, **kwargs)[:-1] + b'\x00'

        with patch.object(lab, 'shell', wrong), self.assertRaisesRegex(lab.ROUTES['LAB']['Failure'], 'address'):
            lab.traffic(self.witness)

    def test_relay_drops_a_and_sends_only_b_after_deadline_on_same_socket(self):
        relay = MagicMock()
        server = Mock(witness=self.witness)
        server.stopping.is_set.return_value = False
        handler = Mock(server=server)
        a, b = [lab.peer.DNS_HEADER + ident + lab.ROUTES['dns_query'](name, 1)[2:]
                for name, ident in ((lab.A, b'aa'), (lab.B, b'bb'))]
        relay.recvfrom.side_effect = [(a, self.source), (b, self.source)]
        relay.getsockname.return_value = ('127.0.0.1', 34567)
        ready = [([relay], [], []), ([relay], [], []), ([], [], []), ([], [], []),
                 ([handler.connection], [], [])]
        self.enterContext(patch.object(lab.socket, 'socket')).return_value.__enter__.return_value = relay
        self.enterContext(patch.object(lab.peer, 'isolated', return_value=True))
        self.enterContext(patch.object(lab.select, 'select', side_effect=ready))
        self.enterContext(patch.object(lab.time, 'monotonic', side_effect=[20, 25, 25, 29, 32, 32]))
        lab.Resolver.associate(handler)
        expected = lab.PEER['datagram'](b)[1]
        relay.sendto.assert_called_once_with(expected, self.source)
        self.witness.check()

    def test_requires_shared_socket_and_distinct_upstream_ids(self):
        for ident, options in [(b'aa', {}), (b'bb', {'association': object()}),
                               (b'bb', {'source': ('127.0.0.1', 12346)})]:
            with self.subTest(options=options), self.assertRaisesRegex(Failure, 'association'):
                self.witness = lab.Witness()
                self.send(lab.A, 20, b'aa')
                self.send(lab.B, 25, ident, **options)
                self.witness.sent = 32
                self.witness.check()

    def test_no_retry_or_nonoverlapping_exchange(self):
        self.send(lab.A, 20, b'aa')
        self.send(lab.B, 30, b'bb')
        self.witness.sent = 32
        with self.assertRaisesRegex(Failure, 'overlap'):
            self.witness.check()
        self.send(lab.B, 31, b'cc')
        with self.assertRaisesRegex(Failure, 'retried'):
            self.witness.check()

    def test_requires_release_after_a_before_b_timeout(self):
        self.send(lab.A, 20, b'aa')
        self.send(lab.B, 25, b'bb')
        for sent in (None, 30, 35):
            with self.subTest(sent=sent), self.assertRaisesRegex(Failure, 'deadlines'):
                self.witness.sent = sent
                self.witness.check()

    def test_no_unrelated_dns_or_non_socks_reply(self):
        for packet in (lab.ROUTES['dns_query'](lab.B, 1), b'bad',
                       lab.peer.DNS_HEADER + lab.ROUTES['dns_query']('unrelated.test', 1)):
            self.assertIsNone(self.witness.receive(self.association, self.source, packet, 20))
        self.assertEqual(self.witness.requests, [])


if __name__ == '__main__':
    unittest.main()
