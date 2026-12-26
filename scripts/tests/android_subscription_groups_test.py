"""Offline checks for the disposable Android grouped Xray subscription scenario."""
from argparse import Namespace
from contextlib import contextmanager
import importlib.util
import json
from pathlib import Path
from types import SimpleNamespace
import unittest
from unittest.mock import Mock, call, patch
from urllib.parse import quote


spec = importlib.util.spec_from_file_location(
    'groups_lab', Path(__file__).resolve().parents[1] / 'test-android-subscription-groups.py')
lab = importlib.util.module_from_spec(spec)
spec.loader.exec_module(lab)
Failure = lab.LAB['Failure']


def saved(selected=0, separator=' · '):
    rows = []
    for group in range(1, 95):
        for tag, host, security in [('TCP', '192.0.2.1', 'reality'), ('XHTTP', '192.0.2.2', 'tls')]:
            name = f'Group{group:03}{separator}{tag}'
            kind = tag.lower()
            uri = (f'vless://fixture@{host}:443?type={kind}&security={security}'
                   f'&sni={kind}.invalid#{quote(name)}')
            rows.append(dict(name=name, uri=uri, id=str(len(rows)), subscriptionId='provider'))
    sub = dict(id='provider', url=lab.HTTPS['URL'], title='VelumLab', error='', importFormat='xray',
               importSummary='Импортировано 188 из 188. Пропущено дублей 0.')
    return dict(version=2, profiles=rows, selected=selected, subscriptions=[sub])


class GroupsTests(unittest.TestCase):
    def setUp(self):
        self.enterContext(patch('subprocess.Popen', side_effect=AssertionError('Offline only')))
        self.enterContext(patch('socket.socket', side_effect=AssertionError('No real sockets')))
        self.enterContext(patch('builtins.print'))
        self.shell = self.enterContext(patch.object(lab, 'shell', return_value=b''))

    def test_exactly_two_repeated_outbounds(self):
        payload = lab.fixture()
        self.assertLess(len(payload), 1024 * 1024)
        groups = json.loads(payload)
        self.assertEqual([g['remarks'] for g in groups], [f'Group{i:03}' for i in range(1, 95)])
        self.assertTrue(all(g['outbounds'] == groups[0]['outbounds'] for g in groups))
        tcp, xhttp = groups[0]['outbounds']
        for outbound, tag, address, security in [(tcp, 'TCP', '192.0.2.1', 'reality'),
                                                 (xhttp, 'XHTTP', '192.0.2.2', 'tls')]:
            self.assertEqual(outbound['tag'], tag)
            self.assertEqual(outbound['protocol'], 'vless')
            endpoint, = outbound['settings']['vnext']
            self.assertEqual((endpoint['address'], endpoint['port']), (address, 443))
            stream = outbound['streamSettings']
            self.assertEqual((stream['network'], stream['security']), (tag.lower(), security))
            self.assertEqual(stream[security + 'Settings']['serverName'], tag.lower() + '.invalid')

    def test_requires_disposable(self):
        with self.assertRaisesRegex(Failure, 'disposable'):
            lab.run(Namespace(disposable=False))
        self.shell.assert_not_called()

    def test_group_name_is_independent_of_separator(self):
        for separator in (' · ', ' / ', '—'):
            self.shell.return_value = json.dumps(saved(separator=separator))
            rows, _ = lab.snapshot(0)
            self.assertEqual(rows[0]['name'], 'Group001' + separator + 'TCP')

    def test_detects_collapse_missing_group_wrong_sni_or_duplicate_id(self):
        for change in (
                lambda rows: rows.__delitem__(slice(2, None)),
                lambda rows: rows[0].update(name='TCP', uri=rows[0]['uri'].split('#')[0] + '#TCP'),
                lambda rows: rows[18].update(name=rows[0]['name'], uri=rows[0]['uri']),
                lambda rows: rows[18].update(uri=rows[18]['uri'].replace('tcp.invalid', 'xhttp.invalid')),
                lambda rows: rows[18].update(id=rows[0]['id']),
                lambda rows: rows[18].update(subscriptionId='another')):
            state = saved()
            change(state['profiles'])
            self.shell.return_value = json.dumps(state)
            with self.subTest(change=change), self.assertRaises(Failure):
                lab.snapshot(0)

    @contextmanager
    def provider(self, agent, *, steps):
        self.assertEqual(agent, 'Velum/0.2')
        self.assertEqual(steps, [(200, lab.fixture(), None)])
        self.server = SimpleNamespace(steps=steps, unexpected=False, agent=agent)
        yield self.server

    def request(self):
        request = Mock(server=self.server, path='/velum',
                       headers={'Host': '10.0.2.2:19443', 'User-Agent': 'Velum/0.2'})
        lab.HTTPS['Fixture'].do_GET(request)

    def simulate(self, *, changed=False, refetch=False):
        states = [saved(), saved(187), saved(187)]
        if changed:
            states[-1]['profiles'][42]['id'] = 'changed'

        def shell(command, **kwargs):
            if command == 'run-as app.velum cat no_backup/profiles.json':
                return json.dumps(states.pop(0))
            return b''

        def ui(label, *args, **kwargs):
            if label == 'Файл':
                return {'enabled': 'true', 'bounds': '[0,300][200,500]'}
            return label

        self.shell.side_effect = shell
        self.enterContext(patch.dict(lab.HTTPS, install_lab=Mock(), local_provider=self.provider,
                                     hide_keyboard=Mock()))
        launch = Mock(side_effect=lambda _: self.request() if refetch else None)
        self.enterContext(patch.dict(lab.UPGRADE, guard=Mock(), launch=launch))
        self.enterContext(patch.object(lab, 'ui', side_effect=ui))
        self.enterContext(patch.object(lab, 'tap', side_effect=lambda target:
                                      self.request() if target == 'Добавить провайдера' else None))
        control = self.enterContext(patch.object(lab, 'control', return_value={'focused': 'true'}))
        lab.run(Namespace(disposable=True))
        self.assertFalse(states)
        launch.assert_called_once_with('Group094 · XHTTP')
        control.assert_called_with('Group094 · XHTTP', 'SNI · xhttp.invalid', 'VLESS · XHTTP · TLS')
        self.assertIn(call('input text Group094%sxhttp.invalid && input keyevent ENTER'),
                      self.shell.call_args_list)
        self.assertIn(call('am force-stop app.velum'), self.shell.call_args_list)

    def test_one_fetch_group_and_sni_search_restart(self):
        self.simulate()

    def test_restart_must_preserve_ids(self):
        with self.assertRaisesRegex(Failure, 'Restart changed'):
            self.simulate(changed=True)

    def test_restart_must_not_refetch(self):
        with self.assertRaisesRegex(Failure, 'request sequence'):
            self.simulate(refetch=True)


if __name__ == '__main__':
    unittest.main()
