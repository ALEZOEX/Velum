"""Offline route observer tests. No SDK, adb, emulator or network access."""
from collections import Counter
from contextlib import nullcontext, redirect_stderr, redirect_stdout
import hashlib
import importlib.util
from io import BytesIO, StringIO
import ipaddress
from pathlib import Path
import runpy
import struct
import tempfile
import subprocess
import threading
from types import SimpleNamespace
import unittest
from unittest.mock import Mock, call, patch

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

    def test_geo_files_only_from_pinned_cache(self):
        with self.assertRaises(Failure):
            routes.geo_files(Path('.'))
        data = b'fixture'
        digest = hashlib.sha256(data).hexdigest()
        with tempfile.TemporaryDirectory() as tmp, patch.object(routes, 'GEO', {'test': (digest, len(data))}):
            root = Path(tmp)
            path = root / (digest + '.json')
            with self.assertRaises(Failure):
                routes.geo_files(root)
            for bad in (b'', data + b'!', data.upper()):
                path.write_bytes(bad)
                with self.assertRaises(Failure):
                    routes.geo_files(root)
            path.write_bytes(data)
            self.assertEqual(routes.geo_files(root), {path.name: data})
            path.rename(root / 'other')
            path.symlink_to(root / 'other')
            with self.assertRaises(Failure):
                routes.geo_files(root)

    def test_geo_private_write_checks_readback(self):
        data = b'fixture'
        name = hashlib.sha256(data).hexdigest() + '.json'
        with patch.object(routes, 'shell', side_effect=[b'', b'', data]) as shell:
            routes.install_geo({name: data})
            mkdir, write, read = shell.call_args_list
            self.assertIn('umask 077; mkdir -p no_backup && mkdir no_backup/geo', mkdir.args[0])
            self.assertEqual(write.args, (f"run-as app.velum sh -c 'umask 077; cat >no_backup/geo/{name}'",))
            self.assertEqual(write.kwargs['data'], data)
            self.assertEqual(read.args, (f'run-as app.velum cat no_backup/geo/{name}',))
        with patch.object(routes, 'shell', return_value=b''), self.assertRaises(Failure):
            routes.install_geo({name: data})

    def test_geo_requires_verified_install(self):
        args = SimpleNamespace(disposable=True, apk=Path(__file__), ndk=Path('.'), geo_dir=Path('/cache'),
                               game_geosite=())
        peer = dict(TARGETS=set(), enable_geo=Mock(), route_peer=lambda: nullcontext(Counter))
        with (patch.dict(routes.PREP, guard=Mock(), check_apk=Mock()),
              patch.dict(routes.LAB, adb=Mock(return_value=b'Success\n')),
              patch.object(routes, 'shell', return_value=b'') as shell,
              patch.object(routes.runpy, 'run_path', return_value=peer),
              patch.object(routes.subprocess, 'run'),
              patch.object(routes, 'geo_files', return_value={'file': b'data'}),
              self.assertRaisesRegex(Failure, 'fresh Velum installation')):
            routes.run(args)
        shell.assert_called_once_with('pm list packages -3 -u')

    def test_geo_ui_import_precedes_both_traffic_phases(self):
        base = ['--disposable', '--apk', __file__, '--ndk', '/ndk', '--import-geo-ui']
        for options in ([], ['--geo-dir', '/cache', '--game-geosite', 'riot']):
            with self.assertRaises(SystemExit), redirect_stderr(StringIO()):
                routes.parse_args(base + options)
        args = routes.parse_args(base + ['--geo-dir', '/cache'])
        picker = runpy.run_path(str(routes.HERE / 'test-android-geo-import.py'))
        picker['UPGRADE']['guard'] = Mock()
        picker['CATALOG']['open_catalog'] = Mock()
        picker['import_file'], picker['check_store'] = Mock(), Mock()
        ru, epic = picker['PINS']['geoip:ru'], picker['PINS']['geosite:epicgames']
        files = {ru + '.json': b'ru', epic + '.json': b'epic'}
        peer = dict(TARGETS=set(), DOMAINS=DOMAINS, peer=SimpleNamespace(isolated=Mock()),
                    route_peer=lambda: nullcontext(Counter), enable_geo=lambda: ('ipv4', 'ipv6'))

        def sink(address, *args):
            return nullcontext(SimpleNamespace(marker=SINKS[address], accepted=threading.Event()))

        with (patch.dict(routes.PREP, guard=Mock(), check_apk=Mock()),
              patch.dict(routes.LAB, adb=Mock(return_value=b'Success\n'), emulator=Mock()),
              patch.object(routes, 'shell', return_value=b'package:app.velum\n') as shell,
              patch.object(routes.runpy, 'run_path', side_effect=[peer, picker] * 2),
              patch.object(routes.subprocess, 'run'), patch.object(routes, 'install_geo') as seed,
              patch.object(routes, 'geo_files', return_value=files),
              patch.object(routes, 'direct_sink', sink),
              patch.object(routes, 'direct_probe', return_value=True),
              patch.object(routes, 'phase') as phase, redirect_stdout(StringIO())):
            picker['import_file'].side_effect = picker['LAB']['Failure']('picker failed')
            with self.assertRaisesRegex(Failure, 'picker failed'):
                routes.run(args)
            phase.assert_not_called()
            picker['import_file'].side_effect = None
            events = Mock()
            events.attach_mock(picker['check_store'], 'store')
            events.attach_mock(picker['import_file'], 'pick')
            events.attach_mock(phase, 'phase')
            routes.run(args)
        seed.assert_not_called()
        shell.assert_any_call('am force-stop --user 0 app.velum')
        self.assertEqual(events.mock_calls, [
            call.store({}), call.pick('geoip:ru', 'GeoIP · ru', b'ru', cancel_first=True),
            call.store({ru: b'ru'}), call.pick('epicgames', 'GeoSite · epicgames', b'epic'),
            call.store({ru: b'ru', epic: b'epic'}),
            *(call.phase(Counter, DOMAINS, rules, SINKS, geo=('ipv4', 'ipv6'), games=())
              for rules in (False, True))])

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

    def test_probe_failure_reports_stage_and_peer_hits_without_raw_adb_output(self):
        key = ('A', 'route.test')
        observed = Counter({key: 1})
        result = subprocess.CompletedProcess(['adb'], 142, b'private output', b'private stderr')
        with patch.object(subprocess, 'run', return_value=result):
            with self.assertRaises(Failure) as raised:
                routes.witness(observed.copy, {key}, False,
                               lambda: routes.shell('sensitive command', data=b'secret'))
        self.assertEqual(str(raised.exception),
                         'A probe failed (peer hits=0, other=0): adb shell failed (exit 142)')

        def late_reply():
            observed.update([key, ('UDP', 'unrelated', 123)])
            raise subprocess.TimeoutExpired('sensitive command', 14, output=b'secret')

        with self.assertRaises(Failure) as raised:
            routes.witness(observed.copy, {key}, False, late_reply)
        self.assertEqual(str(raised.exception), 'A probe failed (peer hits=1, other=1): adb timeout')

    def test_counters_must_change_only_for_expected_peer(self):
        key = ('A', 'route.test')
        other = ('AAAA', 'route.test')
        for blocked, delta in ((True, [key]), (False, []), (False, [other]), (False, [key, other])):
            observed = Counter([key])
            with self.assertRaises(Failure):
                routes.witness(observed.copy, {key}, blocked, lambda: observed.update(delta))

    def exercise(self, rules, denial=b'RESET\n', leak=False, geo=False, geo_leak=None,
                 ip_leak=None, isolation=None, tunnels=(b'tun0',), games=(), dns_leak=None):
        domains = DOMAINS
        blocked_names = {'sub.route.test'}
        if geo:
            peer = runpy.run_path(str(routes.HERE / 'test-android-route-peer.py'))
            geo = peer['enable_geo']()
            routes.enable_games(peer, games)
            domains = peer['DOMAINS']
            blocked_names.update(('cdn.riotgames.com', 'cdn.xbox.com', 'cdn.playstation.com'))
            blocked_names.update(('store.epicgames.com', 'epicgames-download1.akamaized.net'))
        observed = Counter()

        def exchange(protocol, address, port, data):
            if port == 53:
                self.assertEqual((protocol, address), ('UDP', '172.28.0.2'))
                name = next(name for name in domains if routes.dns_query(name, 1)[12:-4] == data[12:-4])
                kind = {1: 'A', 28: 'AAAA'}[int.from_bytes(data[-4:-2], 'big')]
                if rules and name in blocked_names:
                    if name == dns_leak:
                        observed[kind, name] += 1
                    return response(data, None)
                if games:
                    self.assertIn(name, peer['TARGETS'])
                    key, answer = peer['dns_reply'](data)
                    observed[key] += 1
                    return b'DATA\n' + answer
                observed[kind, name] += 1
                return response(data, domains[name][int(kind == 'AAAA')])
            if rules and address in SINKS and port == 18080:
                return b'DATA\n' + SINKS[address] + data
            host = data.split(b'Host: ')[-1].split(b'\r\n')[0].decode()
            deny = protocol == 'TCP' and (port == 18081 or host in blocked_names or
                    (geo and address in ('2.16.21.17', '2001:470:5:5c::17')) or
                    (address in ('198.51.100.10', '2001:db8::10') and b'Host: route.test' not in data))
            if rules and deny:
                if leak or address == ip_leak or host == geo_leak:
                    observed[protocol, address, port] += 1
                if isinstance(denial, Exception):
                    raise denial
                return denial
            observed[protocol, address, port] += 1
            return b'DATA\n' + data

        with (patch.object(routes, 'exchange', exchange), redirect_stdout(StringIO()),
              patch.dict(routes.PREP['PEER'], isolation=isolation or Mock()),
              patch.dict(routes.LAB, tunnels=Mock(return_value=tunnels))):
            routes.traffic(observed.copy, domains, rules, SINKS, geo, games)
        return observed

    def test_geo_match_and_lookalike_with_proxy_controls(self):
        self.assertEqual(routes.profile(False, True)['settings']['rules'], [])
        self.assertEqual(routes.profile(True, True)['settings']['rules'], routes.RULES + [
            {'type': 'geoip', 'value': 'ru', 'action': 'block'},
            {'type': 'geosite', 'value': 'epicgames', 'action': 'block'}])
        before, after = self.exercise(False, geo=True), self.exercise(True, geo=True)
        for address, kind in zip(DOMAINS['other.test'], ('A', 'AAAA')):
            for name in ('store.epicgames.com', 'epicgames-download1.akamaized.net'):
                self.assertEqual((before[kind, name], after[kind, name]), (1, 0))
            self.assertEqual(after[kind, 'fakeepicgames.com'], 1)
            key = ('TCP', address, 18080)
            self.assertEqual((before[key], after[key]), (8, 5))
        with self.assertRaisesRegex(Failure, 'peer counters'):
            self.exercise(True, geo=True, geo_leak='store.epicgames.com')

    def test_game_selection_requires_cache_and_checks_selected_sha(self):
        base = ['--disposable', '--apk', 'test.apk', '--ndk', '/ndk']
        self.assertFalse(routes.parse_args(base).game_geosite)
        for options in (['--game-geosite', 'riot'], ['--geo-dir', '/tmp', '--game-geosite', 'unknown']):
            with self.assertRaises(SystemExit), redirect_stderr(StringIO()):
                routes.parse_args(base + options)
        data = b'game'
        digest = hashlib.sha256(data).hexdigest()
        with (tempfile.TemporaryDirectory() as tmp, patch.object(routes, 'GEO', {}),
              patch.dict(routes.GAME_FILES, xbox=(digest, len(data)))):
            args = routes.parse_args(base + ['--geo-dir', tmp, '--game-geosite', 'xbox'])
            path = args.geo_dir / (digest + '.json')
            path.write_bytes(data.upper())
            with self.assertRaisesRegex(Failure, 'Wrong fixture for geosite:xbox'):
                routes.geo_files(args.geo_dir, args.game_geosite)
            path.write_bytes(data)
            self.assertEqual(routes.geo_files(args.geo_dir, args.game_geosite), {path.name: data})

    def test_game_dns_and_host_block_lookalike_and_earlier_exception(self):
        games = {'riot': 'riotgames.com', 'xbox': 'xbox.com', 'playstation': 'playstation.com'}
        self.assertEqual(routes.profile(False, True, games)['settings']['rules'], [])
        expected = routes.profile(True, True)['settings']['rules']
        before = self.exercise(False, geo=True, games=games)
        after = self.exercise(True, geo=True, games=games)
        for game, domain in games.items():
            expected.extend([
                {'type': 'domainExact', 'value': 'allow.' + domain, 'action': 'proxy'},
                {'type': 'geosite', 'value': game, 'action': 'block'},
            ])
            for kind in ('A', 'AAAA'):
                for prefix in ('fake', 'cdn.', 'allow.'):
                    key = (kind, prefix + domain)
                    self.assertEqual((before[key], after[key]), (1, int(prefix != 'cdn.')))
        self.assertEqual(routes.profile(True, True, games)['settings']['rules'], expected)
        for outside in DOMAINS['other.test']:
            key = ('TCP', outside, 18080)
            self.assertEqual((before[key], after[key]), (8 + 3 * len(games), 5 + 2 * len(games)))
        for leak in ('geo_leak', 'dns_leak'):
            with self.assertRaisesRegex(Failure, 'peer counters'):
                self.exercise(True, geo=True, games=['xbox'], **{leak: 'cdn.xbox.com'})

    def test_geoip_country_block_between_adjacent_proxy_controls(self):
        baseline = self.exercise(False)
        before = self.exercise(False, geo=True)
        guard = Mock()
        after = self.exercise(True, geo=True, isolation=guard)
        self.assertEqual(guard.call_count, 6)
        for match, miss in (('2.16.21.17', '2.16.22.17'), ('2001:470:5:5c::17', '2001:470:5:5d::17')):
            for address, expected in ((match, (1, 0)), (miss, (2, 2))):
                key = ('TCP', address, 18080)
                self.assertNotIn(key, baseline)
                self.assertEqual((before[key], after[key]), expected)
            with self.assertRaisesRegex(Failure, 'peer counters'):
                self.exercise(True, geo=True, ip_leak=match)
        with self.assertRaisesRegex(Failure, 'VPN tunnel'):
            self.exercise(True, geo=True, tunnels=())
        with self.assertRaisesRegex(Failure, 'lost isolation'):
            self.exercise(True, geo=True, isolation=Mock(side_effect=[None, Failure('lost isolation')]))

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

    def test_direct_failure_reports_phase_and_port_without_returning_data(self):
        for data, reason in [(b'UNREACHABLE\n', 'unreachable'), (b'EOF\n', 'EOF'),
                             (b'RESET\n', 'reset'), (b'DATA\nprivate', 'wrong payload')]:
            with patch.object(routes, 'exchange', return_value=data):
                with self.assertRaisesRegex(Failure, f'port 18081 before VPN: {reason}$') as error:
                    routes.direct_probe(Counter, '10.0.2.2', b'v4:', preflight=True, port=18081)
                self.assertNotIn('private', str(error.exception))

    def test_direct_accept_on_blocked_port_fails_even_after_eof(self):
        adb = Mock(return_value=b'Success\n')
        args = SimpleNamespace(disposable=True, apk=Path(__file__), ndk=Path('.'),
                               geo_dir=None, game_geosite=(), import_geo_ui=False, require_ipv6_direct=True)
        blocked = []

        def sink(address, isolated, port=18080):
            server = SimpleNamespace(marker=SINKS[address], accepted=threading.Event())
            if port == 18081:
                blocked.append(server)
            return nullcontext(server)

        def phase(snapshot, domains, rules, sinks, geo, games):
            self.assertFalse(games)
            self.assertFalse(geo)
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
              patch.object(routes, 'direct_probe', return_value=True) as probe,
              patch.object(routes, 'phase', phase)):
            with self.assertRaisesRegex(Failure, 'blocked port'):
                routes.run(args)
            probe.side_effect = lambda _, address, *a, **k: address != 'fec0::2'
            with self.assertRaisesRegex(Failure, 'requires a direct IPv6 control'):
                routes.run(args)
        self.assertEqual(peer['TARGETS'], set(SINKS))
        adb.assert_called_with('uninstall', 'app.velum', timeout=45)

    def test_cannot_pass_on_timeout_empty_reply_or_leak(self):
        with self.assertRaisesRegex(Failure, 'TCP probe failed .*adb timeout'):
            self.exercise(True, subprocess.TimeoutExpired('fake', 1))
        for denial in (b'', b'TIMEOUT\n', b'DATA\n', b'RESET\nextra'):
            with self.assertRaises(Failure):
                self.exercise(True, denial)
        with self.assertRaises(Failure):
            self.exercise(True, leak=True)


if __name__ == '__main__':
    unittest.main()
