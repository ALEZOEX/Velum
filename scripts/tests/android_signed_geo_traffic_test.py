"""Offline regression tests for the five-game signed AVD packet checks."""
from argparse import Namespace
from collections import Counter
from contextlib import nullcontext
import importlib.util
from io import BytesIO
from pathlib import Path
import unittest
from unittest.mock import Mock, call, patch


spec = importlib.util.spec_from_file_location(
    'signed_geo_traffic', Path(__file__).resolve().parents[1] / 'test-android-signed-geo-traffic.py')
lab = importlib.util.module_from_spec(spec)
spec.loader.exec_module(lab)
Failure = lab.LAB['Failure']
RouteFailure = lab.ROUTES['LAB']['Failure']


class SignedGeoTrafficTest(unittest.TestCase):
    def setUp(self):
        for target in ('subprocess.Popen', 'socket.socket'):
            self.enterContext(patch(target, side_effect=AssertionError('Offline only')))
        self.enterContext(patch('builtins.print'))
        e = self.e = Mock()
        self.args = Namespace(disposable=True, apk=Path('candidate.apk'), ndk=Path('ndk'),
                              catalog=Path('catalog'), bundle=Path('bundle.json'))
        self.hits = Counter()
        self.marker = b'direct:'
        self.real_guard = lab.PREP['guard']
        self.enterContext(patch.dict(lab.PREP, guard=e.guard, system_ui=e.system, confirm=e.confirm))
        self.enterContext(patch.dict(lab.PREP['PEER'], isolation=e.isolation))
        self.enterContext(patch.dict(lab.SIGNED, candidate=e.candidate, verified_bundle=e.bundle))
        e.candidate.return_value = (self.args.apk, 24000)
        e.bundle.return_value = b'verified'
        self.enterContext(patch.dict(lab.UPGRADE, install=e.install, guard=e.installed))
        self.enterContext(patch.dict(lab.SIGNED['BUNDLE'], import_bundle=e.import_bundle))
        self.enterContext(patch.dict(lab.CATALOG, open_catalog=e.catalog, control=e.control))
        self.enterContext(patch.dict(lab.ROUTING, restart_editor=e.editor, import_profile=e.profile))
        self.enterContext(patch.dict(lab.VPN['SUB'], import_file=e.server))
        self.enterContext(patch.dict(lab.VPN, configure_dns=e.dns))
        self.enterContext(patch.dict(lab.LAB, isolation=e.isolation, emulator=e.emulator,
                                     expect_tunnels=e.tunnels, active=e.active))
        self.enterContext(patch.dict(vars(lab), ui=e.ui, tap=e.tap, shell=e.shell, direct_sink=e.sink))
        e.sink.return_value = nullcontext(self.marker)
        self.enterContext(patch.dict(lab.PEER, route_peer=e.peer))
        e.peer.return_value = nullcontext(self.hits.copy)
        for key in ('DOMAINS', 'TARGETS', 'GEO_TCP'):
            original = lab.PEER[key]
            self.addCleanup(original.update, original.copy())
            self.addCleanup(original.clear)
        self.enterContext(patch.dict(lab.ROUTES, connection=e.connection, exchange=e.exchange))
        e.connection.side_effect = [(('123', 'tun0'), (1, 2)), (('123', 'tun0'), (2, 3))]
        e.exchange.side_effect = self.exchange
        self.enterContext(patch('subprocess.run', side_effect=self.compile))

    def compile(self, command, **kwargs):
        self.assertEqual(kwargs['input'], lab.ROUTES['SOURCE'].encode())
        command[-1].write_bytes(b'inert')

    def exchange(self, protocol, address, port, data):
        if port == 53:
            self.assertEqual((protocol, address), ('UDP', '172.28.0.2'))
            key, reply = lab.PEER['dns_reply'](data)
            self.hits[key] += 1
            return b'DATA\n' + reply
        self.assertEqual(port, 18080)
        host = data.split(b'Host: ')[1].split(b'\r\n')[0].decode()
        if address == '2.16.21.17' and host in ('2.16.21.17', 'fakeepicgames.com'):
            handler = object.__new__(lab.DirectHandler)
            handler.server = Mock(marker=self.marker)
            handler.rfile, handler.wfile = BytesIO(data), BytesIO()
            with patch.object(lab.PEER['peer'], 'isolated', return_value=True):
                handler.handle()
            return b'DATA\n' + handler.wfile.getvalue()
        self.assertIn(host, lab.PEER['TARGETS'] | lab.PEER['GEO_TCP'])
        self.hits[protocol, host, port] += 1
        return b'DATA\n' + data

    def test_imports_pinned_example_then_compares_identical_destinations(self):
        lab.run(self.args)
        e = self.e
        e.guard.assert_called_once_with(disposable_local=True)
        e.candidate.assert_called_once_with(self.args)
        e.install.assert_called_once_with(self.args.apk, 24000, replace=False)
        e.bundle.assert_called_once_with(self.args.bundle, self.args.catalog)
        e.import_bundle.assert_called_once_with(b'verified', cancel_first=False)
        self.assertEqual(lab.PROFILE.name, 'five-games-proxy-ru-direct.json')
        e.profile.assert_called_once_with(lab.PROFILE.read_bytes())
        self.assertEqual(e.editor.call_args_list, [call(1), call(2)])
        e.ui.assert_any_call('Выбрать профиль', 'Разрешить прямой выход?', 'Отмена', unique=True)
        e.dns.assert_called_once_with()
        probes = [c.args for c in e.exchange.call_args_list]
        self.assertEqual(probes[0][:3], ('PREFLIGHT', '2.16.21.17', 18080))
        self.assertEqual([p[1] for p in probes if p[0] == 'TCP'],
                         ['2.16.22.17'] + ['2.16.21.17'] * 11 + ['2.16.22.17'])
        self.assertEqual(sum(b'Host: fakeepicgames.com\r\n' in p[3] for p in probes), 5)
        for name in ('store.epicgames.com', 'steamcommunity.com', 'cdn.riotgames.com',
                     'cdn.xbox.com', 'cdn.playstation.com'):
            self.assertEqual(self.hits['TCP', name, 18080], 1)
            self.assertEqual(self.hits['A', name], 1)
            self.assertEqual(self.hits['AAAA', name], 1)
        e.tunnels.assert_called_once_with(0)

    def hosted_args(self, *options):
        return lab.geo_parser().parse_args([
            '--disposable', '--previous', 'previous.apk', '--apk', 'candidate.apk',
            '--ndk', 'ndk', '--catalog', 'catalog', '--bundle', 'bundle.json',
            '--hosted', '--preview', '2', *options])

    def test_hosted_forwards_official_pair_after_ci_guard(self):
        args = self.hosted_args('--official')
        lab.run(args)
        self.e.guard.assert_called_once_with(disposable_local=False)
        self.e.candidate.assert_called_once_with(args)
        self.assertTrue(args.official)
        self.assertEqual(args.preview, 2)
        self.e.bundle.assert_called_once_with(args.bundle, args.catalog)
        self.e.tunnels.assert_called_once_with(0)

    def test_hosted_requires_official_before_guard(self):
        with self.assertRaisesRegex(Failure, '--hosted requires --official'):
            lab.run(self.hosted_args())
        self.e.guard.assert_not_called()
        self.e.candidate.assert_not_called()

    def test_hosted_rejects_unregistered_job_before_apk_checks(self):
        self.e.guard.side_effect = self.real_guard
        with patch.dict('os.environ', {}, clear=True), self.assertRaisesRegex(
                lab.PREP['LAB']['Failure'], 'hosted Velum Android dispatch'):
            lab.run(self.hosted_args('--official'))
        self.e.candidate.assert_not_called()
        self.e.sink.assert_not_called()

    def test_rejects_bundle_before_starting_any_server(self):
        self.e.bundle.side_effect = lab.SIGNED['LAB']['Failure']('unverified')
        with self.assertRaisesRegex(lab.SIGNED['LAB']['Failure'], 'unverified'):
            lab.run(self.args)
        self.e.sink.assert_not_called()
        self.e.install.assert_not_called()

    def test_preflight_requires_positive_sink_before_install(self):
        self.e.exchange.side_effect = lambda *args: b'EOF\n'
        with self.assertRaisesRegex(Failure, 'TCP witness'):
            lab.run(self.args)
        self.e.install.assert_not_called()
        self.assertIn('rm -f ' + lab.ROUTES['CLIENT'], self.e.shell.call_args.args[0])

    def test_rejects_socks_leak_even_when_direct_reply_succeeds(self):
        def leak(protocol, address, port, data):
            if protocol == 'TCP' and address == lab.RU:
                self.hits[protocol, address, port] += 1
            return self.exchange(protocol, address, port, data)

        self.e.exchange.side_effect = leak
        with self.assertRaisesRegex(RouteFailure, 'peer counters'):
            lab.run(self.args)
        self.e.tunnels.assert_called_once_with(0)

    def test_rejects_dns_reply_without_peer_witness(self):
        def bypass(protocol, address, port, data):
            if port == 53:
                return b'DATA\n' + lab.PEER['dns_reply'](data)[1]
            return self.exchange(protocol, address, port, data)

        self.e.exchange.side_effect = bypass
        with self.assertRaisesRegex(RouteFailure, 'peer counters'):
            lab.run(self.args)
        self.e.tunnels.assert_called_once_with(0)

    def test_rejects_game_echo_without_peer_witness(self):
        def bypass(protocol, address, port, data):
            if b'Host: steamcommunity.com\r\n' in data:
                return b'DATA\n' + data
            return self.exchange(protocol, address, port, data)

        self.e.exchange.side_effect = bypass
        with self.assertRaisesRegex(RouteFailure, 'peer counters'):
            lab.run(self.args)
        self.e.tunnels.assert_called_once_with(0)


if __name__ == '__main__':
    unittest.main()
