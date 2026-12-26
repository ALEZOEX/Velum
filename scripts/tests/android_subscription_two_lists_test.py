"""Offline checks for the two-array Android HTTPS subscription lab."""
from argparse import Namespace
from contextlib import contextmanager
import gzip
import importlib.util
import json
from pathlib import Path
from types import SimpleNamespace
import unittest
from unittest.mock import Mock, call, patch


spec = importlib.util.spec_from_file_location(
    'two_lists_lab', Path(__file__).resolve().parents[1] / 'test-android-subscription-two-lists.py')
lab = importlib.util.module_from_spec(spec)
spec.loader.exec_module(lab)
Failure = lab.LAB['Failure']


def store(selected):
    rows = []
    for i in range(1, 189):
        group, kind, security = ('North', 'tcp', 'reality') if i % 2 else ('South', 'xhttp', 'tls')
        name = f'{group}{i:03}'
        uri = (f'vless://fixture@192.0.2.1:443?type={kind}&security={security}'
               f'&sni=front{i}.invalid#{name}')
        rows.append(dict(id=str(i), name=name, uri=uri, subscriptionId='provider'))
    sub = dict(id='provider', url=lab.HTTPS['URL'], title='VelumLab', userAgent='Velum/0.2',
               error='', lastUpdated=42, importFormat='xray',
               importSummary='Импортировано 188 из 188. Пропущено дублей 0.')
    return dict(version=2, profiles=rows, selected=selected, subscriptions=[sub])


class TwoListsTests(unittest.TestCase):
    def setUp(self):
        self.enterContext(patch('subprocess.Popen', side_effect=AssertionError('Offline only')))
        self.enterContext(patch('socket.socket', side_effect=AssertionError('No real sockets')))
        self.enterContext(patch('builtins.print'))
        self.shell = self.enterContext(patch.object(lab, 'shell', return_value=b''))

    def test_requires_disposable(self):
        with self.assertRaisesRegex(Failure, 'disposable'):
            lab.run(Namespace(disposable=False))
        self.shell.assert_not_called()

    def test_two_pretty_arrays_on_distinct_lines(self):
        body = lab.fixture()
        self.assertLess(len(body), 1024 * 1024)
        left, right = body.split(b'\n]\n[\n')
        first, second = json.loads(left + b']'), json.loads(b'[' + right)
        self.assertEqual((len(first), len(second)), (94, 94))
        self.assertEqual(first + second, json.loads(lab.X['fixture']()))
        self.assertEqual(second[-1]['remarks'], 'South188')
        stream = second[-1]['outbounds'][0]['streamSettings']
        self.assertEqual((stream['network'], stream['tlsSettings']['serverName']),
                         ('xhttp', 'front188.invalid'))

    @contextmanager
    def provider(self, agent, *, steps):
        self.assertEqual(agent, 'Velum/0.2')
        (status, data, encoding), = steps
        self.assertEqual((status, encoding), (200, 'gzip'))
        self.assertEqual(gzip.decompress(data), lab.fixture())
        self.server = SimpleNamespace(steps=steps, unexpected=False)
        yield self.server

    def simulate(self, states, *, refetch=False):
        def shell(command, **kwargs):
            if command == 'run-as app.velum cat no_backup/profiles.json':
                return json.dumps(states.pop(0))
            return b''

        def launch(name):
            self.server.unexpected = refetch

        self.shell.side_effect = shell
        self.enterContext(patch.dict(lab.HTTPS, install_lab=Mock(), local_provider=self.provider,
                                     import_url=lambda: self.server.steps.pop()))
        guard, start = Mock(), Mock(side_effect=launch)
        self.enterContext(patch.dict(lab.UPGRADE, guard=guard, launch=start))
        control, ui = Mock(return_value={'focused': 'true'}), Mock()
        self.enterContext(patch.dict(lab.X['select_by_sni'].__globals__, shell=self.shell,
                                     ui=ui, tap=Mock(), control=control))
        lab.run(Namespace(disposable=True))
        self.assertFalse(states)
        self.shell.assert_any_call('input text front188.invalid && input keyevent ENTER')
        ui.assert_any_call('Профилей 1 из 188')
        control.assert_called_with('South188', 'SNI · front188.invalid', 'VLESS · XHTTP · TLS')
        self.shell.assert_any_call('am force-stop app.velum')
        start.assert_called_once_with('South188')
        self.assertEqual(guard.call_args_list, [call(installed=True)] * 2)

    def test_one_fetch_last_sni_and_restart(self):
        self.simulate([store(0), store(187), store(187)])

    def test_rejects_truncation_or_duplicate_ids_across_lists(self):
        for count in (2, 94, 188):
            state = store(0)
            rows = state['profiles']
            del rows[count:]
            if count == 188:
                rows[94]['id'] = rows[0]['id']
            with self.subTest(count=count), self.assertRaises(Failure):
                self.simulate([state])

    def test_requires_last_selection_and_unchanged_store(self):
        with self.assertRaisesRegex(Failure, 'selection'):
            self.simulate([store(0), store(0)])
        changed = store(187)
        changed['profiles'][94]['id'] = 'replaced'
        with self.assertRaisesRegex(Failure, 'Restart changed'):
            self.simulate([store(0), store(187), changed])

    def test_restart_must_not_refetch(self):
        with self.assertRaisesRegex(Failure, 'request sequence'):
            self.simulate([store(0), store(187), store(187)], refetch=True)


if __name__ == '__main__':
    unittest.main()
