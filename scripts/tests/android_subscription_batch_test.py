"""Offline checks for the two-source lab. No sockets or Android commands."""
import importlib.util
import io
import json
import unittest
import xml.etree.ElementTree as ET
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import Mock, patch

spec = importlib.util.spec_from_file_location(
    'batch_lab', Path(__file__).resolve().parents[1] / 'test-android-subscription-batch.py')
lab = importlib.util.module_from_spec(spec)
spec.loader.exec_module(lab)


def request(server, path, agent=lab.HTTPS['DEFAULT_AGENT']):
    handler = object.__new__(lab.BatchProvider)
    handler.server = server
    handler.path = path
    handler.headers = {'User-Agent': agent, 'Host': '10.0.2.2:19443'}
    handler.send_response = handler.send_error = lambda status: setattr(handler, 'status', status)
    handler.send_header = lambda *args: None
    handler.end_headers = lambda: None
    handler.wfile = io.BytesIO()
    handler.do_GET()
    return handler.status, handler.wfile.getvalue()


def state():
    sources = [{'id': str(i), 'url': url, 'title': lab.HTTPS['TITLE'], 'error': '',
                'lastUpdated': 'initial', 'importFormat': 'xray', 'userAgent': lab.HTTPS['DEFAULT_AGENT'],
                'importSummary': 'Импортировано 2 из 2. Пропущено дублей 0.'}
               for i, url in enumerate(lab.URLS)]
    rows = [{'subscriptionId': str(i // 2), 'id': str(i)} for i in range(4)]
    return {'subscriptions': sources, 'profiles': rows}


def home(*actions):
    nodes = [ET.Element('node', text='VPN'), ET.Element('node', text=f'Все серверы · {lab.COUNT}'),
             ET.Element('node', scrollable='true', bounds='[0,100][600,1100]')]
    return nodes + [ET.Element('node', text=label, clickable='true', enabled='true',
                              bounds=f'[200,{y}][300,{y + 60}]') for label, y in actions]


class BatchTest(unittest.TestCase):
    def test_import_notice_requires_one_complete_frame_and_reports_only_flags(self):
        labels = ('Открыть серверы подписки', '№2 VelumLab', 'North001', 'Подключить VPN')
        frames = [[ET.Element('node', text=text) for text in row]
                  for row in [(*labels[:2], 'private-marker'), labels[2:]]]
        with patch.dict(lab.X, app_screens=lambda: frames), patch.object(lab, 'tap') as tap, \
                self.assertRaisesRegex(lab.LAB['Failure'], '0011,1100') as error:
            lab.open_second_source()
        tap.assert_not_called()
        self.assertNotIn('private-marker', str(error.exception))
        self.assertNotIn('North001', str(error.exception))

    def test_merged_second_source_is_diagnostic_only(self):
        frame = [ET.Element('node', text=text) for text in (
            'Скрыть результат импорта', 'private-marker №2 VelumLab Открыть серверы подписки',
            'Импортировано 2', 'North001', 'Подключить VPN')]
        with patch.dict(lab.X, app_screens=lambda: [frame]), patch.object(lab, 'tap') as tap, \
                self.assertRaisesRegex(lab.LAB['Failure'], '0011/11111') as error:
            lab.open_second_source()
        tap.assert_not_called()
        self.assertNotIn('private-marker', str(error.exception))
        self.assertNotIn('VelumLab', str(error.exception))

    def test_open_duplicate_source_reveals_only_its_filtered_rows(self):
        title = '№2 VelumLab'
        button = ET.Element('node', text='Открыть серверы подписки', clickable='true')
        notice = [button] + [ET.Element('node', text=text)
                             for text in (title, 'North001', 'Подключить VPN', 'Подписки')]
        tab = ET.Element('node', text='Подписки')
        start = [tab, ET.Element('node', text='Фильтр по подписке\n' + title),
                 ET.Element('node', text='Профилей 2 из 4  ·  TCP-адресов 1'),
                 ET.Element('node', scrollable='true', bounds='[20,120][700,1120]')]
        row = ET.Element('node', text='North003\nSNI · front3.invalid')
        frames = iter([[notice], [notice, start, start + [row]]])
        with patch.dict(lab.X, app_screens=lambda: next(frames)), patch.object(lab, 'tap') as tap, \
                patch.object(lab, 'shell') as shell, patch.object(lab, 'saved') as saved:
            self.assertIs(lab.open_second_source(), saved.return_value)
        saved.assert_called_once_with(2, 2)
        self.assertEqual([item.args[0] for item in tap.call_args_list], [button, tab])
        shell.assert_called_once_with('input swipe 360 920 360 720 600')

    def test_second_source_requires_same_frame_and_never_echoes_a_dump(self):
        tab = ET.Element('node', text='Подписки')
        count = ET.Element('node', text='Профилей 2 из 4  ·  TCP-адресов 1')
        row = ET.Element('node', text='North003')
        good = [tab, count, row]
        invalid = [[good + [ET.Element('node', text=name)]] for name in ('North001', 'South002', '№1 VelumLab')]
        invalid += [[good + [tab]], [[tab, count], [tab, row]], [good + [ET.Element('node', hint=lab.URLS[1])]],
                    [[tab, row, ET.Element('node', text='Профилей 4  ·  TCP-адресов 1')]],
                    [[tab, row, ET.Element('node', text='Профилей 2 из 4  ·  TCP-адресов 2')]],
                    [good + [ET.Element('node', text='Подключить VPN')]]]
        for frames in invalid:
            with patch.dict(lab.X, app_screens=lambda: frames), patch.object(lab, 'shell') as shell, \
                    self.assertRaises(lab.LAB['Failure']) as raised:
                lab.second_source_tab('№2 VelumLab')
            shell.assert_not_called()
            self.assertNotIn(lab.URLS[0], str(raised.exception))
            self.assertNotIn('North001', str(raised.exception))

    def test_missing_source_control_reports_only_fixed_flags(self):
        frame = [ET.Element('node', text=text) for text in
                 ('Подписки', 'private-marker', 'Подключить VPN', 'North001')]
        with patch.dict(lab.X, app_screens=lambda: [frame] * 2), \
                self.assertRaisesRegex(lab.LAB['Failure'], '110001') as raised:
            lab.second_source_tab('№2 VelumLab')
        self.assertNotIn('private-marker', str(raised.exception))

    def test_home_refresh_preserves_selected_duplicate_and_waits_for_commit(self):
        target = 'Обновить подписку · №1 VelumLab'
        collapse = home(('Свернуть все', 800))
        before = home(('Обновить', 500))
        after = home(('Обновить', 300), (target, 850))
        screens = iter([[collapse, collapse], [before, home((target, 950)), after, after]])
        original = ([{'id': 'a'}], {'id': 'first', 'lastUpdated': 'initial'})
        selected = ([{'id': 'b'}], {'id': 'second', 'lastUpdated': 'initial'})
        current = (original[0], dict(original[1], lastUpdated='later'))
        server = SimpleNamespace(steps={}, unexpected=False, agent=lab.HTTPS['DEFAULT_AGENT'])
        taps = []

        def tap(node):
            taps.append(lab.LAB['label'](node))
            if len(taps) == 2:
                self.assertIs(node, after[-1])
                self.assertEqual(server.steps, {'/velum': lab.response(1, 2)})
                self.assertEqual(request(server, '/velum')[0], 200)

        with patch.dict(lab.UPGRADE, guard=Mock()), patch.dict(lab.X, app_screens=lambda: next(screens)), \
                patch.object(lab, 'shell') as shell, patch.object(lab, 'tap', tap), patch.object(lab, 'ui') as ui, \
                patch.object(lab.time, 'sleep'), patch('builtins.print'), \
                patch.object(lab, 'saved', side_effect=[[original, selected], [original, selected],
                                                        [current, selected]]) as saved:
            lab.refresh_from_home(server, original, selected)
        self.assertEqual(taps, ['Свернуть все', target])
        shell.assert_called_once_with('input swipe 300 900 300 500 700')
        ui.assert_called_once_with('Развернуть все', 'VPN', 'Все серверы · 188', unique=True,
                                   absent=('Свернуть все', 'Отключить VPN'))
        self.assertEqual(saved.call_count, 3)
        saved.assert_called_with(2, 186, selected=187)

    def test_home_search_rejects_unsafe_or_missing_controls(self):
        target = ('Свернуть все', 800)
        for nodes, gestures in [([], 0), (home(target, target), 0),
                                (home(('Отключить VPN', 300)), 0), (home(), 4)]:
            with self.subTest(gestures=gestures), patch.dict(lab.X, app_screens=lambda: [nodes] * 6), \
                    patch.object(lab, 'shell') as shell:
                with self.assertRaises(lab.LAB['Failure']):
                    lab.home_button(target[0])
                self.assertEqual(shell.call_count, gestures)

    def test_collapse_must_not_change_selection_or_trigger_a_refresh(self):
        server = SimpleNamespace(steps={}, unexpected=False)
        with patch.dict(lab.UPGRADE, guard=Mock()), patch.object(lab, 'ui'), \
                patch.object(lab, 'home_button', side_effect=lambda name: name), \
                patch.object(lab, 'tap') as tapped, patch.object(lab, 'saved', return_value=['first', 'other']):
            with self.assertRaisesRegex(lab.LAB['Failure'], 'Collapsing'):
                lab.refresh_from_home(server, 'first', 'selected')
        tapped.assert_called_once_with('Свернуть все')
        self.assertFalse(server.steps)

    def test_home_refresh_fails_closed_without_retapping(self):
        for fault in ('wrong path', 'other source changed', 'no commit'):
            server = SimpleNamespace(steps={}, unexpected=False, agent=lab.HTTPS['DEFAULT_AGENT'])
            original = ([], {'id': 'first', 'lastUpdated': 'initial'})
            selected = ([], {'id': 'second', 'lastUpdated': 'initial'})

            def tap(button):
                if button != 'Свернуть все':
                    request(server, '/velum2' if fault == 'wrong path' else '/velum')

            other = original if fault == 'other source changed' else selected
            with self.subTest(fault=fault), patch.dict(lab.UPGRADE, guard=Mock()), \
                    patch.object(lab, 'home_button', side_effect=lambda name: name), \
                    patch.object(lab, 'tap', side_effect=tap) as tapped, patch('builtins.print'), \
                    patch.object(lab, 'ui'), patch.object(lab, 'saved',
                                                        side_effect=[[original, selected], [original, other]]), \
                    patch.object(lab.time, 'monotonic', side_effect=[0, 1, 31]), \
                    patch.object(lab.time, 'sleep') as sleep:
                with self.assertRaises(lab.LAB['Failure']):
                    lab.refresh_from_home(server, original, selected)
                self.assertEqual(tapped.call_count, 2)
                self.assertEqual(sleep.call_count, int(fault == 'no commit'))

    def test_import_context_tracks_home_state_and_target(self):
        for second, context, target in (
            (False, ('Добавить сервер',), lab.URLS[0]),
            (True, (lab.HTTPS['FIRST'], 'Подключить VPN'), lab.URLS[1]),
        ):
            with self.subTest(second=second):
                actions = []
                ui = Mock()
                button = ET.Element('node', text='Добавить провайдера', clickable='true', enabled='true')
                taps = []
                start = lab.HTTPS['import_url']
                with patch.dict(start.__globals__, ui=ui,
                                tap=taps.append, shell=actions.append,
                                hide_keyboard=lambda: None), \
                        patch.dict(lab.X, control=lambda: {'focused': 'true'},
                                   app_screens=lambda: [[button], [button]]), \
                        patch.dict(lab.LAB, control_center=lambda _: (10, 30)):
                    start(second_source=second)
                self.assertEqual(taps.count(button), 1)
                self.assertEqual(ui.call_args_list[0].args, ('Добавить сервер или подписку', *context))
                self.assertEqual(actions[0], f'input text {target}')

    def test_expanded_two_source_fixture_preserves_global_order(self):
        first = json.loads(lab.response(1, 2)[1])
        second = json.loads(lab.response(*range(3, lab.COUNT + 1))[1])
        self.assertEqual(len(second), 186)
        self.assertEqual(first + second, json.loads(lab.X['fixture']()))

    def test_refresh_must_advance_time_and_keep_existing_rows(self):
        before = ([{'id': 'a'}], {'id': 'source', 'lastUpdated': 'initial'})
        changed = {'id': 'source', 'lastUpdated': 'later'}
        for after in (before, ([{'id': 'b'}], changed), ([], changed)):
            with self.assertRaises(lab.LAB['Failure']):
                lab.updated(before, after)
        lab.updated(before, ([{'id': 'a'}, {'id': 'c'}], changed))

    def test_order_and_extra_requests(self):
        first, second = lab.PATHS
        server = SimpleNamespace(steps={first: (503, b'', None), second: lab.response(3, 4, 5)},
                                 unexpected=False, agent=lab.HTTPS['DEFAULT_AGENT'])
        with patch('builtins.print'):
            status, body = request(server, second)
            self.assertEqual(status, 200)
            self.assertEqual(json.loads(body), json.loads(lab.X['fixture'](5))[2:])
            self.assertEqual(request(server, first), (503, b''))
        lab.consumed(server)
        self.assertEqual(request(server, second)[0], 400)
        with self.assertRaises(lab.LAB['Failure']):
            lab.consumed(server)

    def test_rejects_wrong_agent_and_path(self):
        first, second = lab.PATHS
        for path, agent in [(first, 'wrong'), (second, lab.HTTPS['DEFAULT_AGENT'])]:
            server = SimpleNamespace(steps={first: lab.response(1, 2)}, unexpected=False,
                                     agent=lab.HTTPS['DEFAULT_AGENT'])
            self.assertEqual(request(server, path, agent)[0], 400)
            self.assertTrue(server.unexpected)

    def test_membership_and_error_owner(self):
        store = state()
        with patch.dict(lab.X, check_store=lambda *_: store):
            left, right = lab.saved(2, 2)
            self.assertEqual(len(left[0]), 2)
            store['subscriptions'][1]['error'] = lab.HTTPS['ERROR']
            with self.assertRaises(lab.LAB['Failure']):
                lab.saved(2, 2, failed=True)
            right[1]['error'] = ''
            store['profiles'][0]['subscriptionId'] = '1'
            with self.assertRaises(lab.LAB['Failure']):
                lab.saved(2, 2)
            store['profiles'][2]['subscriptionId'] = '0'
            with self.assertRaises(lab.LAB['Failure']):
                lab.saved(2, 2)


if __name__ == '__main__':
    unittest.main()
