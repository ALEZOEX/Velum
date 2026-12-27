"""Offline regression tests for provider approval in the disposable Android lab."""
import base64
from copy import deepcopy
import hashlib
import importlib.util
import json
from pathlib import Path
from types import SimpleNamespace
import unittest
from unittest.mock import Mock, patch


spec = importlib.util.spec_from_file_location(
    'provider_lab', Path(__file__).resolve().parents[1] / 'test-android-provider-routing.py')
lab = importlib.util.module_from_spec(spec)
spec.loader.exec_module(lab)
Failure = lab.LAB['Failure']


class ProviderRoutingTests(unittest.TestCase):
    def setUp(self):
        self.enterContext(patch('subprocess.Popen', side_effect=AssertionError('Offline only')))
        self.enterContext(patch('socket.socket', side_effect=AssertionError('No real sockets')))
        self.enterContext(patch('builtins.print'))
        self.shell = self.enterContext(patch.object(lab, 'shell', return_value=b''))

    def test_requires_disposable(self):
        with self.assertRaisesRegex(Failure, 'disposable'):
            lab.run(SimpleNamespace(disposable=False))

    def test_discovery_fixture(self):
        for site in [None, 'epicgames', lab.MISSING]:
            with self.subTest(site=site):
                short, full = lab.responses(site)
                links = base64.b64decode(short[1], validate=True).decode().splitlines()
                self.assertEqual(len(links), 4)
                self.assertGreater(len(full[1]), 1024 * 1024)
                auto, *rows = json.loads(full[1])
                self.assertEqual(len(rows), 187)
                self.assertEqual(auto['routing']['balancers'], [
                    dict(tag='best', selector=['node-'], strategy=dict(type='leastPing'))])
                self.assertEqual(auto['outbounds'][-2:], rows[0]['outbounds'][1:])
                self.assertEqual(len(auto['outbounds']), 189)
                for i, row in enumerate(rows):
                    node = auto['outbounds'][i]
                    self.assertTrue(node['tag'].startswith('node-'))
                    self.assertEqual(dict(node, tag='proxy'), row['outbounds'][0])
                    self.assertEqual(row['routing'], rows[0]['routing'])
                for row, target in [(auto, {'balancerTag': 'best'}),
                                    (rows[0], {'outboundTag': 'proxy'})]:
                    self.assertEqual(row['routing']['domainStrategy'], 'AsIs')
                    block, direct, final = row['routing']['rules']
                    self.assertEqual(final, dict(type='field', network='tcp,udp', **target))
                    self.assertEqual(block['domain'], (['geosite:' + site] if site else []) +
                                     [f'domain:blocked{i}.invalid' for i in range(92)])
                    self.assertEqual(direct['ip'], ['192.0.2.0/24'] +
                                     (['geoip:ru'] if site == 'epicgames' else []))
                self.assertEqual(auto['routing']['rules'][:-1], rows[0]['routing']['rules'][:-1])

    def test_review_scroll_and_geo_gate(self):
        for site, status, enabled in [(None, '', 'true'), ('epicgames', 'Геобаз готово · 2 из 2', 'true'),
                                      (lab.MISSING, 'Геобаз готово · 0 из 1', 'false')]:
            with self.subTest(site=site):
                n = len(lab.expected_policy(site)['rules'])
                close = {'bounds': '[100,800][300,900]', 'enabled': 'true'}
                title = {'bounds': '[100,100][300,200]', 'enabled': 'true'}
                approve = {'enabled': enabled}
                screens = Mock(side_effect=[
                    iter([['Предложение провайдера', f'Все правила · {n}', 'Не хватает геобаз · 1']]),
                    iter([[status, lab.ACCEPT]])])
                with patch.object(lab, 'ui', side_effect=[close, title, approve]), patch.dict(
                        lab.X, app_screens=screens, label_lines=lambda line: [line]):
                    result = lab.review(site, n)
                    self.assertIs(result, close if site == lab.MISSING else approve)
                    self.assertEqual(screens.call_count, 2)

    def test_missing_geo_must_disable_approval(self):
        labels = ['Предложение провайдера', 'Все правила · 96', 'Не хватает геобаз · 1',
                  'Геобаз готово · 0 из 1', lab.ACCEPT]
        with patch.object(lab, 'ui', return_value={'enabled': 'true', 'bounds': '[1,1][3,4]'}), \
                patch.dict(lab.X, app_screens=lambda: iter([labels]), label_lines=lambda l: [l]):
            with self.assertRaisesRegex(Failure, 'approval control'):
                lab.review(lab.MISSING, 96)

    def test_approval_scope_and_membership(self):
        policy = lab.expected_policy('epicgames')
        rows = [dict(uri=f'vless://fixture{i}#label') for i in range(187)]
        hashes = [hashlib.sha256(f'vless://fixture{i}'.encode()).hexdigest() for i in range(187)]
        sub = dict(autoTransports=hashes, suggestedRouting=policy)
        settings = dict(routeMode='global', routeProfile='Основной', routeProfiles=[], rules=[],
                        dns='https://1.1.1.1/dns-query', directDns='local')
        self.enterContext(patch.dict(lab.FULL, snapshot=lambda *_: (rows, sub)))
        self.shell.side_effect = lambda _: json.dumps(dict(
            settings=settings, profiles=rows, subscriptions=[sub]))
        lab.snapshot(policy)
        with self.assertRaisesRegex(Failure, 'approval state'):
            lab.snapshot(policy, approved=True)
        sub['approvedRouting'] = deepcopy(policy)
        lab.snapshot(policy, approved=True)
        with self.assertRaisesRegex(Failure, 'approval state'):
            lab.snapshot(policy)
        sub['approvedRouting']['rules'].reverse()
        with self.assertRaisesRegex(Failure, 'approval state'):
            lab.snapshot(policy, approved=True)
        del sub['approvedRouting']
        settings['rules'] = policy['rules']
        with self.assertRaisesRegex(Failure, 'global settings'):
            lab.snapshot(policy)
        settings['rules'] = []
        hashes[-1] = hashes[0]
        with self.assertRaisesRegex(Failure, 'leastPing'):
            lab.snapshot(policy)

    def test_order_and_persistence(self):
        for site in [None, lab.MISSING]:
            policy = lab.expected_policy(site)
            pending = ([], dict(suggestedRouting=policy), {})
            saved = pending if site else ([], dict(pending[1], approvedRouting=policy), {})
            events = []

            def snapshot(_, *, approved=False):
                events.append('approved' if approved else 'pending')
                return saved if approved else pending

            def tap(_):
                events.append('close' if site else 'accept')

            with patch.object(lab, 'paste'), patch.object(lab, 'review'), \
                    patch.object(lab, 'ui'), patch.object(lab, 'snapshot', side_effect=snapshot), \
                    patch.object(lab, 'tap', side_effect=tap), patch.dict(
                        lab.UPGRADE, guard=Mock(), launch=lambda _: events.append('restart')):
                lab.exercise(SimpleNamespace(steps=[], unexpected=False), site)
                self.assertEqual(events, ['pending', 'close', 'pending', 'restart', 'pending']
                                 if site else ['pending', 'accept', 'approved', 'restart', 'approved'])


if __name__ == '__main__':
    unittest.main()
