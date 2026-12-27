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
        self.status = {}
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
                               connectedAt='now')
        else:
            self.assertEqual(path, 'status')
        return self.status.copy()

    def exercise(self):
        lab.check_profile_sources(self.api, 'baseline', self.tcp, self.udp)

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
