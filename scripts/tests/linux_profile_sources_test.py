"""Offline checks for same-URI source replacements in the isolated Linux lab."""
import hashlib
import importlib.util
import io
import json
from pathlib import Path
import unittest
from unittest.mock import Mock, call, patch


path = Path(__file__).resolve().parents[1] / 'test-linux-network.py'
spec = importlib.util.spec_from_file_location('lab', path)
lab = importlib.util.module_from_spec(spec)
spec.loader.exec_module(lab)


class ProfileSourcesTest(unittest.TestCase):
    def setUp(self):
        self.api = Mock(side_effect=self.control)
        self.tcp, self.udp = Mock(), Mock()
        self.status = dict(linuxTunUdpLeaseVersion=2)
        self.stream = Mock()
        self.stream.getresponse.side_effect = self.response
        self.isolation = Mock()
        self.routes = Mock(side_effect=['active', 'active', 'active', 'baseline'])
        for mock in (
            patch.multiple(lab, require_isolation=self.isolation, run=Mock(return_value='[]'),
                           routing_snapshot=self.routes, reverse_path_drops=Mock(return_value=0)),
            patch.object(lab.socket, 'if_nametoindex', return_value=7),
            patch.object(lab.http.client, 'HTTPConnection', return_value=self.stream),
            patch.object(lab, 'print'),
        ):
            mock.start()
            self.addCleanup(mock.stop)

    def response(self):
        path = self.stream.request.call_args.args[1]
        reply = io.StringIO(json.dumps({'peer': '198.19.0.2', 'path': path}))
        reply.status = 200
        return reply

    def control(self, path, body=None, expected=200):
        if path == 'disconnect':
            self.status = dict(state='disconnected', activeSource='', activeRuleDigest='', connectionPending=False)
        elif path == 'connect':
            if expected == 400:
                return dict(self.status, error='invalid')
            fields = [r[k] for r in body['settings']['rules'] for k in ('action', 'type', 'value')]
            packed = json.dumps(['velum-rules-v1', '', *fields], separators=(',', ':'))
            self.status = dict(state='running', mode='tun', activeSource=body['profileSource'],
                               activeRuleDigest=hashlib.sha256(packed.encode()).hexdigest(), connectionPending=False,
                               activeProfile=hashlib.sha256(body['uri'].encode()).hexdigest()[:16],
                               engine='sing-box+xray' if 'type=xhttp' in body['uri'] else 'sing-box',
                               connectedAt='now', processRouteGuard=True, profileSourceSupported=True,
                               linuxTunUdpLeaseVersion=2)
        else:
            self.assertEqual(path, 'status')
        return self.status.copy()

    def exercise(self):
        lab.check_profile_sources(self.api, 'baseline', self.tcp, self.udp)

    def process_switches(self, wrong_peer=None):
        target, direct = '198.19.0.2', '198.18.0.1'
        launcher = Path('/fixture/EpicGamesLauncher.exe')
        denied = 'blocked.fixture.test'
        expected = [
            (str(launcher), direct, 'fixture.test'), (lab.sys.executable, target, 'fixture.test'),
            (str(launcher), direct, denied),
            # First remove the direct exception, then explicitly proxy the launcher.
            (str(launcher), target, 'fixture.test'), (lab.sys.executable, target, 'fixture.test'),
            (str(launcher), target, 'fixture.test'), (lab.sys.executable, target, 'fixture.test'),
            (str(launcher), target, 'fixture.test'), (lab.sys.executable, direct, 'fixture.test'),
            (str(launcher), target, denied), (lab.sys.executable, direct, denied),
            (str(launcher), target, denied), (lab.sys.executable, direct, denied),
            (str(launcher), direct, denied), (lab.sys.executable, direct, denied),
        ]
        self.routes.side_effect = ['baseline']
        lab.run.side_effect = lambda *args: '[]' if args == ('ip', '-j', 'link') else 'dev velum0'
        paths = []

        def observe(command, *, timeout, text):
            i = len(paths)
            exe, peer, host = expected[i]
            self.assertEqual(command[:4], [exe, '-I', '-S', '-c'])
            compile(command[4], '<process-probe>', 'exec')
            address, path, requested_host, packet = command[5:]
            self.assertEqual((address, requested_host), (target, host))
            self.assertNotIn(path, paths)
            paths.append(path)
            opposite = direct if peer == target else target
            http_peer = opposite if wrong_peer == (i, 'tcp') else peer
            udp_peer = opposite if wrong_peer == (i, 'udp') else peer
            proof = None if i in (2, 9, 10) and wrong_peer != (i, 'tcp') else {'peer': http_peer, 'path': path}
            return json.dumps(proof) + '\n' + packet + udp_peer + '\n'

        blocked = []
        with patch.object(lab.subprocess, 'check_output', side_effect=observe), \
                patch.object(lab, 'check_udp_reuse', side_effect=lambda *a, **k: []) as reuse:
            lab.check_xhttp_process_rules(self.api, 'vless://fixture?type=xhttp', 'baseline',
                                          launcher, target, direct, blocked)
        self.assertEqual([(c.args[1], c.kwargs['selected']) for c in reuse.call_args_list],
                         [(dst, only) for only in (False, True) for dst in (target, 'fd00:19::2')])
        self.assertEqual(len(paths), len(expected))
        self.assertEqual(blocked, [paths[2], paths[9], paths[10]])
        requests = [c.args[1] for c in self.api.call_args_list if c.args[0] == 'connect']
        self.assertEqual(len({(r['uri'], r['profileSource']) for r in requests}), 1)
        for i, request in enumerate(requests):
            if i in (1, 6):
                self.assertNotIn('requireLinuxTunUdpLeaseVersion', request)
                self.assertNotIn('requireLinuxTunUdpLease', request)
            else:
                self.assertIs(request['requireLinuxTunUdpLease'], True)
                self.assertEqual(request['requireLinuxTunUdpLeaseVersion'], 2)
        selected, rejected = requests[3:5]
        self.assertIs(selected['requireProcessRouteGuard'], True)
        self.assertEqual(selected['exclusions'], [])
        self.assertRegex(selected['profileSource'], '^[0-9a-f]{16}$')
        self.assertEqual(selected['settings']['mode'], 'tun')
        self.assertEqual(selected['settings']['routeMode'], 'rules')
        rules = selected['settings']['rules']
        reordered = dict(selected['settings'], rules=[rules[1], rules[0], *rules[2:]])
        self.assertEqual(rejected, dict(selected, settings=reordered))
        self.assertIn(call('connect', rejected, 400), self.api.call_args_list)
        rows = [[(r['type'], r['value'], r['action']) for r in req['settings']['rules']] for req in requests]
        fallback = [('protocol', proto, 'direct') for proto in ('tcp', 'udp')]
        self.assertEqual(rows, [
            [('domainExact', denied, 'block'), ('process', launcher.name, 'direct'),
             ('protocol', 'tcp', 'proxy'), ('protocol', 'udp', 'proxy')],
            [('domainExact', denied, 'block'), ('protocol', 'tcp', 'proxy'), ('protocol', 'udp', 'proxy')],
            [('domainExact', denied, 'block'), ('process', launcher.name, 'proxy'),
             ('protocol', 'tcp', 'proxy'), ('protocol', 'udp', 'proxy')],
            [('domainExact', denied, 'block'), ('process', str(launcher), 'proxy'), *fallback],
            [('process', str(launcher), 'proxy'), ('domainExact', denied, 'block'), *fallback],
            [('process', launcher.name, 'proxy'), *fallback], fallback])

    def test_xhttp_process_switches(self):
        self.process_switches()

    def test_xhttp_refuses_service_without_udp_lease_before_connect(self):
        for version in (None, True, 0, 1, 2.0, '2', 3):
            with self.subTest(version=version):
                self.status = dict(linuxTunUdpLease=True, linuxTunUdpLeaseVersion=version)
                self.api.reset_mock()
                with self.assertRaisesRegex(AssertionError, 'Missing Linux UDP owner checks'):
                    self.process_switches()
                self.api.assert_called_once_with('status')

    def test_xhttp_must_detect_http_leak(self):
        with self.assertRaisesRegex(AssertionError, 'blocked.fixture.test'):
            self.process_switches((2, 'tcp'))

    def test_xhttp_selected_requires_isolation_before_api(self):
        self.isolation.side_effect = RuntimeError('missing namespace')
        with self.assertRaisesRegex(RuntimeError, 'missing namespace'):
            self.process_switches()
        self.api.assert_not_called()

    def test_xhttp_selected_must_preserve_tun_on_rejection(self):
        with patch.object(lab.socket, 'if_nametoindex', side_effect=[7, 8]):
            with self.assertRaisesRegex(AssertionError, 'replaced the TUN'):
                self.process_switches()

    def test_xhttp_selected_must_detect_wrong_routes_and_block_leaks(self):
        for i in range(3, 11):
            for proto, evidence in [('tcp', 'fixture.test'), ('udp', 'game:')]:
                with self.subTest(probe=i, proto=proto), self.assertRaisesRegex(AssertionError, evidence):
                    self.process_switches((i, proto))

    def test_xhttp_must_detect_direct_leak_in_proxy_only_mode(self):
        for proto, evidence in [('tcp', 'blocked.fixture.test'), ('udp', 'game:')]:
            with self.subTest(proto=proto), self.assertRaisesRegex(AssertionError, evidence):
                self.process_switches((11, proto))

    def test_xhttp_must_detect_stale_udp_after_removal(self):
        with self.assertRaisesRegex(AssertionError, 'game:'):
            self.process_switches((13, 'udp'))

    def test_isolation_precedes_connections(self):
        self.isolation.side_effect = RuntimeError('missing namespace')
        with self.assertRaises(RuntimeError):
            self.exercise()
        self.api.assert_not_called()

    def test_both_families_repeat_second_policy_after_each_rejection(self):
        self.exercise()
        first, second, bad_rule, bad_source = [c.args for c in self.api.call_args_list if c.args[0] == 'connect']
        a, b = first[1], second[1]
        self.assertEqual(a['uri'], b['uri'])
        self.assertNotEqual(a['profileSource'], b['profileSource'])
        for req in (a, b):
            self.assertRegex(req['profileSource'], '^[0-9a-f]{16}$')
        self.assertEqual(bad_rule[2], 400)
        self.assertEqual(bad_rule[1]['profileSource'], a['profileSource'])
        self.assertEqual(bad_rule[1]['settings']['rules'][0]['value'], '198.19.0.2/99')
        self.assertEqual(bad_source, ('connect', dict(a, profileSource=a['profileSource'].upper()), 400))
        self.assertEqual(self.stream.request.call_count, 3)
        self.assertEqual(self.api.call_args_list.count(call('status')), 5)
        names = ['one.fixture.test', 'two.fixture.test', 'three.fixture.test', 'four.fixture.test']
        tcp, udp = [], []
        for req in (a, b, b, b):
            rules = req['settings']['rules']
            self.assertEqual([r['value'] for r in rules], names + ['stun', 'udp'])
            actions = [r['action'] for r in rules]
            self.assertEqual(actions, ['direct', 'proxy', 'block', 'direct', 'direct', 'proxy'] if req == a
                             else ['proxy', 'direct', 'direct', 'block', 'block', 'direct'])
            for peer, direct in [('198.19.0.2', '198.18.0.1'), ('fd00:19::2', 'fd00:18::1')]:
                seen = {'proxy': peer, 'direct': direct, 'block': None}
                tcp.extend(call(seen[action], peer, name) for name, action in zip(names, actions))
                udp.extend([call(seen[actions[5]], address=peer), call(seen[actions[4]], stun=True, address=peer)])
        self.assertEqual(self.tcp.call_args_list, tcp)
        self.assertEqual(self.udp.call_args_list, udp)

    def test_stale_status_despite_successful_connect_fails(self):
        def stale(*args):
            result = self.control(*args)
            if args == ('status',) and self.api.call_count == 4:
                result['activeSource'] = self.api.call_args_list[0].args[1]['profileSource']
            return result
        self.api.side_effect = stale
        with self.assertRaises(AssertionError):
            self.exercise()

    def test_rejected_candidate_must_preserve_routes(self):
        self.routes.side_effect = ['active', 'changed']
        with self.assertRaisesRegex(AssertionError, 'changed routes'):
            self.exercise()


if __name__ == '__main__':
    unittest.main()
