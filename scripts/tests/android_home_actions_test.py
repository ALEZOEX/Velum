"""Offline evidence checks for the disposable Android home actions lab."""
import argparse
import importlib.util
import json
from pathlib import Path
import unittest
from unittest.mock import MagicMock, Mock, call, patch


spec = importlib.util.spec_from_file_location(
    'home_lab', Path(__file__).resolve().parents[1] / 'test-android-home-actions.py')
lab = importlib.util.module_from_spec(spec)
spec.loader.exec_module(lab)
Failure = lab.LAB['Failure']


def store(selected=0, count=2):
    rows = [dict(name=name, id=str(i), subscriptionId='provider', lastChecked=None,
                 uri=f'vless://fixture@{host}:{port}')
            for i, (name, (host, port)) in enumerate(zip((lab.FIRST, lab.SECOND), lab.ENDPOINTS))]
    sub = dict(id='provider', title='VelumLab', url=lab.HTTPS['URL'], lastUpdated=str(count), error='')
    return dict(version=2, profiles=rows[:count], selected=selected, subscriptions=[sub])


def screen(name, message):
    host = 'front1.invalid' if name == lab.FIRST else 'front2.invalid'
    return [{'content-desc': f'{name}\nTCP\nSNI · {host}'}, {'text': lab.OFF},
            {'text': lab.POWER}, {'text': message}]


class HomeTests(unittest.TestCase):
    def setUp(self):
        self.enterContext(patch('subprocess.Popen', side_effect=AssertionError('Offline only')))
        self.enterContext(patch('socket.socket', side_effect=AssertionError('No real sockets')))
        self.enterContext(patch.dict(lab.LAB, tunnels=lambda: [], uplinks=lambda: {}))
        self.state = store()
        self.shell = self.enterContext(patch.object(lab, 'shell', side_effect=self.command))
        self.select = self.enterContext(patch.object(lab.select, 'select', return_value=([], [], [])))
        self.peer = Mock()
        self.stream = MagicMock()
        self.stream.recv.return_value = b''
        self.peer.accept.return_value = self.stream, None

    def command(self, cmd, **kwargs):
        return json.dumps(self.state).encode() if cmd.endswith('profiles.json') else b''

    def test_requires_opt_in_before_opening_sockets(self):
        with self.assertRaisesRegex(Failure, 'disposable'):
            lab.run(argparse.Namespace(disposable=False, apk=Path(__file__)))
        self.shell.assert_not_called()

    def test_https_adds_only_the_loopback_peer(self):
        first, full = lab.responses()
        rows = json.loads(full[1])
        self.assertEqual(len(rows), 2)
        self.assertEqual(json.loads(first[1]), rows[:1])
        targets = [row['outbounds'][0]['settings']['vnext'][0] for row in rows]
        self.assertEqual([(t['address'], t['port']) for t in targets],
                         [('127.0.0.1', 19080), ('10.0.2.2', 19081)])

    def test_vpn_or_wrong_endpoint_fails_without_exposing_profile(self):
        for key, value in [('tunnels', ['tun0']), ('uplinks', {'VPN': 1})]:
            with patch.dict(lab.LAB, {key: lambda: value}), self.assertRaisesRegex(Failure, 'VPN'):
                lab.snapshot(0, 2)
        self.state['profiles'][0]['uri'] = 'vless://secret@192.0.2.1:443'
        with self.assertRaises(Failure) as raised:
            lab.snapshot(0, 2)
        self.assertNotIn('secret', str(raised.exception))

    def test_selected_card_requires_matching_sni_on_the_same_node(self):
        nodes = screen(lab.FIRST, 'Пинг TCP · нет соединения')
        self.assertTrue(lab.selected_card(nodes, lab.FIRST))
        self.assertFalse(lab.selected_card(nodes * 2, lab.FIRST))
        nodes[0] = {'content-desc': lab.FIRST + '\nSNI · front2.invalid'}
        nodes.append({'text': 'SNI · front1.invalid'})
        self.assertFalse(lab.selected_card(nodes, lab.FIRST))

    def test_selection_must_be_an_integer_index(self):
        for value in (False, True, 0.0, 1.0):
            with self.subTest(value=value), self.assertRaises(Failure):
                self.state['selected'] = value
                lab.snapshot(int(value), 2)

    def test_ping_must_preserve_selected_profile_identity(self):
        saved = lab.snapshot(0, 2)
        nodes = screen(lab.FIRST, 'Пинг TCP · нет соединения')
        for field in ('selection', 'identity'):
            self.state = store()
            if field == 'selection':
                self.state['selected'] = 1
            else:
                self.state['profiles'][0]['id'] = 'new'
            with patch.dict(lab.X, app_screens=lambda **kwargs: [nodes]), self.assertRaises(Failure):
                lab.probe_result(self.peer, saved, 0, 'Пинг TCP · ')

    def test_positive_label_needs_new_empty_stream(self):
        self.state = store(1)
        saved = lab.snapshot(1, 2)
        nodes = screen(lab.SECOND, 'Пинг TCP · <1 мс')
        with patch.dict(lab.X, app_screens=lambda **kwargs: [nodes]):
            with self.assertRaisesRegex(Failure, 'No connection'):
                lab.probe_result(self.peer, saved, 1, 'Пинг TCP · ')
            self.select.return_value = ([self.peer], [], [])
            self.stream.recv.return_value = b'x'
            with self.assertRaisesRegex(Failure, 'payload'):
                lab.probe_result(self.peer, saved, 1, 'Пинг TCP · ')
            self.stream.recv.return_value = b''
            with self.assertRaisesRegex(Failure, 'Unexpected TCP'):
                lab.probe_result(self.peer, saved, 1, 'Пинг TCP · ')

    def test_rejects_split_evidence_and_success_for_closed_port(self):
        nodes = screen(lab.FIRST, 'Пинг TCP · нет соединения')
        dumps = [nodes[:3], nodes[3:], screen(lab.FIRST, 'Пинг TCP · 1 мс')]
        with patch.dict(lab.X, app_screens=lambda **kwargs: dumps), self.assertRaises(Failure):
            lab.probe_result(self.peer, lab.snapshot(0, 2), 0, 'Пинг TCP · ')

    def restart_nodes(self):
        return screen(lab.SECOND, 'Пинг') + [
            {'text': 'Автоподбор'}, {'text': 'Обновить'}, {'text': 'Проверить HTTPS'}]

    def test_rejects_stale_session_measurement_after_restart(self):
        nodes = self.restart_nodes() + [{'text': 'Последний замер TCP · 1 мс'}]
        with patch.dict(lab.X, app_screens=lambda: [nodes]), self.assertRaisesRegex(Failure, 'Stale'):
            lab.restart_screen()

    def test_only_home_actions_then_restart(self):
        server = Mock(steps=[1], unexpected=False)
        self.state = store(count=1)
        guard, launch = Mock(), Mock()
        self.enterContext(patch.dict(lab.UPGRADE, guard=guard, launch=launch))
        self.enterContext(patch.dict(lab.HTTPS, import_url=Mock()))
        dumps = [[screen(lab.FIRST, 'Пинг TCP · нет соединения')],
                 [screen(lab.SECOND, 'Выбран лучший · TCP · <1 мс')],
                 [screen(lab.SECOND, 'Пинг TCP · 17 мс')],
                 [self.restart_nodes()]]
        self.enterContext(patch.dict(lab.X, app_screens=Mock(side_effect=dumps)))
        empty, ready = ([], [], []), ([self.peer], [], [])
        self.select.side_effect = [empty, empty, ready, empty, ready, empty, empty]

        def tap(button):
            if button == 'Обновить':
                server.steps.clear()
                self.state = store()
            elif button == 'Только TCP':
                self.state['selected'] = 1

        with patch.object(lab, 'ui', side_effect=lambda first, *args, **kwargs: first), \
                patch.object(lab, 'tap', side_effect=tap) as taps, patch('builtins.print') as output:
            lab.exercise(server, self.peer)
        self.assertEqual(taps.call_args_list,
                         [call('Обновить'), call('Пинг'), call('Автоподбор'), call('Только TCP'), call('Пинг')])
        self.assertEqual(self.peer.accept.call_count, 2)
        launch.assert_called_once_with(lab.SECOND)
        self.assertEqual(guard.call_args_list, [call(installed=True)] * 2)
        self.assertNotIn('://', str(output.call_args_list))


if __name__ == '__main__':
    unittest.main()
