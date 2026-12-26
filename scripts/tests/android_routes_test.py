"""Offline route observer tests. No SDK, adb, emulator or network access."""
from collections import Counter
from contextlib import nullcontext, redirect_stdout
import importlib.util
from io import BytesIO, StringIO
import ipaddress
from pathlib import Path
import struct
import subprocess
import threading
from types import SimpleNamespace
import unittest
from unittest.mock import Mock, patch

spec = importlib.util.spec_from_file_location(
    'routes', Path(__file__).resolve().parents[1] / 'test-android-routes.py')
routes = importlib.util.module_from_spec(spec)
spec.loader.exec_module(routes)
Failure = routes.LAB['Failure']
SINKS = {'10.0.2.2': b'ipv4:', 'fec0::2': b'ipv6:'}
DOMAINS = {name: (f'198.51.100.{number}', f'2001:db8::{number}')
           for number, name in enumerate(('route.test', 'sub.route.test', 'other.test'), 11)}


def response(query, address):
    data = b'DATA\n' + query[:2]
    if address is None:
        return data + struct.pack('!5H', 0x8005, 1, 0, 0, 0) + query[12:]
    record = ipaddress.ip_address(address).packed
    return (data + struct.pack('!5H', 0x8580, 1, 1, 0, 0) + query[12:] + b'\xc0\x0c'
            + query[-4:] + struct.pack('!IH', 30, len(record)) + record)


class RoutesTest(unittest.TestCase):
    def test_requires_confirmation_and_fresh_local_guard_before_install(self):
        guard, adb = Mock(side_effect=Failure('not fresh')), Mock()
        with patch.dict(routes.PREP, guard=guard), patch.dict(routes.LAB, adb=adb):
            with self.assertRaisesRegex(Failure, 'Disposable'):
                routes.run(SimpleNamespace(disposable=False))
            guard.assert_not_called()
            with self.assertRaisesRegex(Failure, 'not fresh'):
                routes.run(SimpleNamespace(disposable=True))
            guard.assert_called_once_with(disposable_local=True)
            adb.assert_not_called()

    def test_profile_order(self):
        self.assertEqual(routes.profile(False)['settings']['rules'], [])
        settings = routes.profile(True)['settings']
        self.assertEqual(settings['routeMode'], 'rules')
        self.assertEqual([(r['type'], r['action']) for r in settings['rules']], [
            ('domainExact', 'proxy'), ('domain', 'block'), ('protocol', 'proxy'),
            ('cidr', 'block'),
            ('cidr', 'block'), ('port', 'block'), ('ip', 'direct'), ('ip', 'direct')])
        self.assertEqual([r['value'] for r in settings['rules'] if r['action'] == 'direct'], list(SINKS))

    def test_refused_is_specific_and_correlated(self):
        query = routes.dns_query('sub.route.test', 28)
        valid = response(query, None)
        routes.check_dns(query, valid, None)
        for raw in (b'', b'RESET\n', valid + b'x', valid[:-1], valid.replace(b'sub', b'bad'),
                    valid[:5] + bytes([valid[5] ^ 1]) + valid[6:],
                    valid[:8] + b'\x03' + valid[9:], response(query, '2001:db8::12')):
            with self.assertRaises(Failure):
                routes.check_dns(query, raw, None)

    def test_bad_address_or_record_type(self):
        query = routes.dns_query('route.test', 1)
        good = response(query, '198.51.100.11')
        for raw in (good[:-1], good[:-1] + b'\x0a', good + b'x', response(query, None),
                    good.replace(b'\xc0\x0c\x00\x01', b'\xc0\x0c\x00\x1c')):
            with self.assertRaises(Failure):
                routes.check_dns(query, raw, '198.51.100.11')

    def test_counters_must_change_only_for_expected_peer(self):
        key = ('A', 'route.test')
        other = ('AAAA', 'route.test')
        for blocked, delta in ((True, [key]), (False, []), (False, [other]), (False, [key, other])):
            observed = Counter([key])
            with self.assertRaises(Failure):
                routes.witness(observed.copy, {key}, blocked, lambda: observed.update(delta))

    def exercise(self, rules, denial=b'RESET\n', leak=False):
        observed = Counter()

        def exchange(protocol, address, port, data):
            if port == 53:
                self.assertEqual((protocol, address), ('UDP', '172.28.0.2'))
                name = next(name for name in DOMAINS if routes.dns_query(name, 1)[12:-4] == data[12:-4])
                if rules and name == 'sub.route.test':
                    return response(data, None)
                kind = {1: 'A', 28: 'AAAA'}[int.from_bytes(data[-4:-2], 'big')]
                observed[kind, name] += 1
                return response(data, DOMAINS[name][int(kind == 'AAAA')])
            if rules and address in SINKS and port == 18080:
                return b'DATA\n' + SINKS[address] + data
            deny = protocol == 'TCP' and (port == 18081 or b'Host: sub.route.test' in data or
                    (address in ('198.51.100.10', '2001:db8::10') and b'Host: route.test' not in data))
            if rules and deny:
                if leak:
                    observed[protocol, address, port] += 1
                if isinstance(denial, Exception):
                    raise denial
                return denial
            observed[protocol, address, port] += 1
            return b'DATA\n' + data

        with patch.object(routes, 'exchange', exchange), redirect_stdout(StringIO()):
            routes.traffic(observed.copy, DOMAINS, rules, SINKS)
        return observed

    def test_same_probes_before_and_after_policy(self):
        global_hits, rules_hits = self.exercise(False), self.exercise(True, b'EOF\n')
        for alias in SINKS:
            self.assertEqual(global_hits['TCP', alias, 18080], 1)
            self.assertEqual(rules_hits['TCP', alias, 18080], 0)
            self.assertEqual(global_hits['TCP', alias, 18081], 1)
            self.assertEqual(rules_hits['TCP', alias, 18081], 0)
        for outside in DOMAINS['other.test']:
            self.assertEqual(rules_hits['TCP', outside, 18080], 2)
        for address, outside, kind in zip(('198.51.100.10', '2001:db8::10'), DOMAINS['other.test'],
                                          ('A', 'AAAA')):
            for key in ((kind, 'sub.route.test'), ('TCP', outside, 18081)):
                self.assertEqual((global_hits[key], rules_hits[key]), (1, 0))
            self.assertEqual(rules_hits[kind, 'route.test'], 1)
            self.assertEqual(rules_hits['UDP', address, 18080], 1)
            self.assertEqual(global_hits['TCP', address, 18080], 2)
            self.assertEqual(rules_hits['TCP', address, 18080], 1)

    def test_sink_requires_isolation_and_loopback(self):
        with patch.object(routes, 'DirectServer') as server:
            with self.assertRaises(Failure), routes.direct_sink('10.0.2.2', lambda: False):
                self.fail('unexpected TCP sink')
            server.assert_not_called()
        for address in routes.ALIASES.values():
            for isolated, client in ((False, address), (True, '192.0.2.1'), (True, address)):
                server = SimpleNamespace(server_address=(address, 18080), marker=b'test:', accepted=Mock(),
                                         isolated=Mock(return_value=isolated))
                data = b'a' * 32 + b'\n'
                handler = SimpleNamespace(server=server, client_address=(client, 12345),
                                          rfile=BytesIO(data), wfile=BytesIO())
                routes.DirectHandler.handle(handler)
                expected = server.marker + data if isolated and client == address else b''
                self.assertEqual(handler.wfile.getvalue(), expected)
                self.assertEqual(server.accepted.set.called, bool(expected))

    def test_direct_requires_exact_response_and_no_proxy(self):
        for address, marker in SINKS.items():
            for reply in (b'RESET\n', b'EOF\n', b'', b'UNREACHABLE\n', b'DATA\n' + marker + b'stale'):
                with patch.object(routes, 'exchange', return_value=reply), self.assertRaises(Failure):
                    routes.direct_probe(Counter, address, marker)
            observed = Counter()

            def leak(protocol, host, port, data):
                observed[protocol, host, port] += 1
                return b'DATA\n' + marker + data

            with patch.object(routes, 'exchange', leak), self.assertRaises(Failure):
                routes.direct_probe(observed.copy, address, marker)
            with patch.object(routes, 'exchange', lambda *args: b'DATA\n' + args[-1]), self.assertRaises(Failure):
                routes.direct_probe(Counter, address, marker)

    def test_only_unreachable_ipv6_before_vpn_can_be_unverified(self):
        with patch.object(routes, 'exchange', return_value=b'UNREACHABLE\n'), redirect_stdout(StringIO()) as out:
            self.assertFalse(routes.direct_probe(Counter, 'fec0::2', b'v6:', preflight=True))
            self.assertIn('UNVERIFIED direct IPv6', out.getvalue())
            with self.assertRaises(Failure):
                routes.direct_probe(Counter, '10.0.2.2', b'v4:', preflight=True)
        with patch.object(routes, 'exchange', side_effect=Failure('adb failed')), self.assertRaises(Failure):
            routes.direct_probe(Counter, 'fec0::2', b'v6:', preflight=True)

    def test_direct_accept_on_blocked_port_fails_even_after_eof(self):
        adb = Mock(return_value=b'Success\n')
        args = SimpleNamespace(disposable=True, apk=Path(__file__), ndk=Path('.'))
        blocked = []

        def sink(address, isolated, port=18080):
            server = SimpleNamespace(marker=SINKS[address], accepted=threading.Event())
            if port == 18081:
                blocked.append(server)
            return nullcontext(server)

        def phase(snapshot, domains, rules, sinks):
            self.assertEqual(sinks, SINKS)
            if rules:
                blocked[-1].accepted.set()

        peer = dict(TARGETS=set(), DOMAINS=DOMAINS, peer=SimpleNamespace(isolated=Mock()),
                    route_peer=lambda: nullcontext(Counter))
        with (patch.dict(routes.PREP, guard=Mock(), check_apk=Mock()),
              patch.dict(routes.LAB, adb=adb, emulator=Mock()),
              patch.object(routes, 'shell', return_value=b'package:app.velum\n'),
              patch.object(routes.runpy, 'run_path', return_value=peer),
              patch.object(routes.subprocess, 'run'),
              patch.object(routes, 'direct_sink', sink),
              patch.object(routes, 'direct_probe', return_value=True),
              patch.object(routes, 'phase', phase),
              self.assertRaisesRegex(Failure, 'blocked port')):
            routes.run(args)
        self.assertEqual(peer['TARGETS'], set(SINKS))
        adb.assert_called_with('uninstall', 'app.velum', timeout=45)

    def test_cannot_pass_on_timeout_empty_reply_or_leak(self):
        with self.assertRaises(subprocess.TimeoutExpired):
            self.exercise(True, subprocess.TimeoutExpired('fake', 1))
        for denial in (b'', b'TIMEOUT\n', b'DATA\n', b'RESET\nextra'):
            with self.assertRaises(Failure):
                self.exercise(True, denial)
        with self.assertRaises(Failure):
            self.exercise(True, leak=True)


if __name__ == '__main__':
    unittest.main()
