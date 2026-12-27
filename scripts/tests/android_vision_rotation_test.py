#!/usr/bin/env python3
"""Offline Vision rotation checks. Never start a server, ADB or an engine."""
from contextlib import nullcontext
import importlib.util
import ipaddress
from pathlib import Path
import struct
import threading
from types import SimpleNamespace
import unittest
from unittest.mock import Mock, patch


path = Path(__file__).resolve().parents[1] / 'test-android-vision-rotation.py'
spec = importlib.util.spec_from_file_location('rotation', path)
r = importlib.util.module_from_spec(spec)
spec.loader.exec_module(r)
Failure = r.LAB['Failure']


def question(kind=1, name=r.QNAME):
    return struct.pack('!6H', 15, 0x100, 1, 0, 0, 0) + name + struct.pack('!HH', kind, 1)


def witness():
    return SimpleNamespace(lock=threading.Lock(), leak=threading.Event(), answered=threading.Event(),
                           transition=threading.Event(), started=threading.Event(), release=threading.Event())


class ResolverTest(unittest.TestCase):
    def test_only_selected_family_returns_positive_uncached_answer(self):
        for addr, wanted in [(r.peer.EMULATOR, 1), (r.SECOND, 1), (r.SECOND6, 28)]:
            for kind in (1, 28):
                data = question(kind, r.QNAME.upper())
                raw = ipaddress.ip_address(addr).packed
                positive = kind == wanted
                header = struct.pack('!6H', 15, 0x8580, 1, int(positive), 0, 0)
                record = struct.pack('!HHHIH', 0xc00c, kind, 1, 0, len(raw)) + raw if positive else b''
                self.assertEqual(r.answer(data, addr), (positive, header + data[12:] + record))

    def test_ignores_response_truncation_other_names_and_types(self):
        for data in (b'', question()[:-1], question(15), question(name=b'\x03foo\0'),
                     question()[:2] + b'\x80' + question()[3:], question()[:-1] + b'\x02'):
            self.assertIsNone(r.answer(data, r.SECOND))

    def test_stale_answer_and_nodata_cannot_prove_refresh_and_dns_leak_is_sticky(self):
        dns = witness()
        sock = Mock()
        r.rotate(dns, r.SECOND)
        r.Resolver((question(), sock), ('127.0.0.1', 42), dns)
        self.assertTrue(dns.answered.is_set())
        r.rotate(dns, r.SECOND6)
        r.Resolver((question(), sock), ('127.0.0.1', 42), dns)
        self.assertFalse(dns.answered.is_set())
        r.Resolver((question(name=b'\x100123456789abcdef\x06vision\x04test\0'), sock), ('127.0.0.1', 42), dns)
        self.assertTrue(dns.leak.is_set())
        self.assertEqual(sock.sendto.call_count, 2)
        r.rotate(dns, r.peer.EMULATOR)
        self.assertTrue(dns.leak.is_set())


class ScenarioTest(unittest.TestCase):
    def test_disposable_gate_precedes_adb(self):
        with patch.dict(r.PREP, guard=Mock(side_effect=AssertionError)), self.assertRaises(Failure):
            r.run(SimpleNamespace(disposable=False))

    def test_same_credentials_distinct_http_origins_and_shared_guest_dns(self):
        vision = dict(tag='vision', type='vless', listen=r.peer.LOCAL, listen_port=19444,
                      users=[{'flow': 'xtls-rprx-vision'}], tls={'reality': {'enabled': True}})
        for addr in (r.SECOND, r.SECOND6):
            cfg = r.config([{}, {'tag': 'handshake'}, vision], addr, (30100, 30101), 30102)
            _, first, second = cfg['inbounds']
            self.assertEqual(second, dict(first, tag='second', listen=addr))
            a, b, dns, reject = cfg['route']['rules']
            self.assertEqual((a['inbound'], a['override_port']), (['vision'], 30100))
            self.assertEqual(b, dict(a, inbound=['second'], override_port=30101))
            self.assertEqual((dns['inbound'], dns['override_port']), (['vision', 'second'], 30102))
            self.assertEqual(reject, {'action': 'reject'})

    def test_active_change_then_new_session_with_fresh_lookup(self):
        original, current = ('101',), ('102',)
        dns = witness()
        dns.answered.set()
        events = []

        def traffic(uri, resolver, nonce, session):
            events.append((nonce, session, resolver.answered.is_set()))

        with patch('builtins.print'), patch.object(r, 'shell'), patch.object(r, 'connected', side_effect=[
                nullcontext(original), nullcontext(current)]), patch.object(r, 'traffic', traffic), \
                patch.object(r, 'same_ip') as hold, patch.object(r, 'refresh') as refresh, patch('time.sleep'):
            r.exercise('uri', dns, [b'first', b'second'], r.SECOND)
            hold.assert_called_once_with('uri', dns, original, b'first')
            refresh.assert_called_once_with('uri', dns, original, r.SECOND)
        self.assertEqual(events, [(b'first', original, True), (b'second', original, True), (b'first', current, False)])
        self.assertEqual(dns.address, r.peer.EMULATOR)

    def test_rejects_stale_refresh_and_network_change(self):
        dns = witness()
        dns.answered = Mock()
        dns.answered.wait.return_value = False
        with patch('time.monotonic', side_effect=[0, 86]), self.assertRaisesRegex(Failure, 'Missing active'):
            r.refresh('uri', dns, ('101',), r.SECOND)
        dns.answered.wait.return_value = True
        dns.transition.set()
        with patch.object(r, 'shell'), patch.object(r, 'session', return_value=('102',)), self.assertRaisesRegex(
                Failure, 'uplink changed'):
            r.refresh('uri', dns, ('101',), r.SECOND)

    def test_direct_hit_during_replacement_fails_even_if_session_stays(self):
        dns = witness()
        dns.answered = Mock()
        dns.answered.wait.return_value = True
        with patch.object(r, 'shell', side_effect=lambda *a, **k: dns.leak.set()), \
                patch.object(r, 'session', return_value=('101',)), self.assertRaisesRegex(Failure, 'escaped'):
            r.refresh('uri', dns, ('101',), r.SECOND)

    def test_pending_stream_must_deliver_expected_nonce(self):
        for response, ok in [(b'HTTP/1.0 200 OK\r\n\r\nfirst', True), (b'', False),
                             (b'HTTP/1.0 200 OK\r\n\r\nsecond', False)]:
            dns = witness()
            dns.started.set()
            with patch('builtins.print'), patch('subprocess.Popen') as popen, patch.object(r, 'refresh') as refresh, \
                    (nullcontext() if ok else self.assertRaises(Failure)):
                client = popen.return_value.__enter__.return_value
                client.wait.return_value = 0
                client.stdout.read.return_value = response
                r.same_ip('uri', dns, ('101',), b'first')
            refresh.assert_called_once_with('uri', dns, ('101',), r.peer.EMULATOR)
            self.assertTrue(dns.release.is_set())

    def test_rejects_no_fresh_lookup_direct_leak_or_stalled_tun(self):
        identity = ('101', 'tun0')
        for fresh, leak, after, reason in [(False, False, (2, 2), 'fresh'),
                                           (True, True, (2, 2), 'escaped'),
                                           (True, False, (2, 1), 'bidirectional')]:
            dns = witness()
            if fresh:
                dns.answered.set()
            if leak:
                dns.leak.set()
            counters = Mock(side_effect=[{'tun0': (1, 1)}, {'tun0': after}])
            with patch.dict(r.LAB, counters=counters, http=Mock()), patch.object(r, 'session', return_value=identity), \
                    self.assertRaisesRegex(Failure, reason):
                r.traffic('uri', dns, b'nonce', identity)


if __name__ == '__main__':
    unittest.main()
