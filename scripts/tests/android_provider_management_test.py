"""Offline checks for disposable Android provider management."""
from argparse import Namespace
from contextlib import contextmanager
import importlib.util
import json
from pathlib import Path
from types import SimpleNamespace
import unittest
from unittest.mock import Mock, patch
from xml.etree.ElementTree import Element


spec = importlib.util.spec_from_file_location(
    'management_lab', Path(__file__).resolve().parents[1] / 'test-android-provider-management.py')
lab = importlib.util.module_from_spec(spec)
spec.loader.exec_module(lab)
Failure = lab.LAB['Failure']


def node(label, **attrs):
    return Element('node', {'content-desc': label, **attrs})


class ManagementTests(unittest.TestCase):
    def setUp(self):
        self.enterContext(patch('subprocess.Popen', side_effect=AssertionError('Offline only')))
        self.enterContext(patch('socket.socket', side_effect=AssertionError('No real sockets')))
        self.enterContext(patch('builtins.print'))
        self.shell = self.enterContext(patch.object(lab, 'shell', return_value=b''))
        self.tap = self.enterContext(patch.object(lab, 'tap'))
        self.source = dict(id='new', title='VelumLab', url=lab.NEXT_URL, lastUpdated='t1',
                           error='', importFormat='xray', importSummary=lab.SUMMARY,
                           userAgent='Velum/0.2')
        self.rows = [dict(subscriptionId='new', id=str(i)) for i in range(4)]
        self.server = SimpleNamespace(steps=[], unexpected=False)
        self.store = Mock()
        self.screens = Mock()
        self.enterContext(patch.dict(lab.X, check_store=self.store, app_screens=self.screens))

    def test_requires_disposable(self):
        with self.assertRaisesRegex(Failure, 'disposable'):
            lab.run(Namespace(disposable=False))
        self.shell.assert_not_called()

    def test_mask_must_cover_all_attributes(self):
        for attr in ('text', 'hint', 'content-desc'):
            self.screens.return_value = [[node('Ссылка скрыта'), node('Показать'),
                                          Element('node', {attr: 'prefix ' + lab.NEXT_URL})]]
            with self.assertRaisesRegex(Failure, 'exposed') as caught:
                lab.screen('Показать', 'Ссылка скрыта')
            self.assertNotIn(lab.URL, str(caught.exception))

    def test_search_requires_one_menu_in_matching_window(self):
        menu = node('Действия с сервером')
        details = node('South004\nSNI · front4.invalid')
        self.screens.return_value = [[menu], [details], [menu, details, menu]]
        with self.assertRaisesRegex(Failure, 'Ambiguous'):
            lab.screen('Действия с сервером', 'South004', 'SNI · front4.invalid')
        self.screens.return_value = [[menu, details]]
        self.assertIs(lab.screen('Действия с сервером', 'South004', 'SNI · front4.invalid'), menu)

    def test_removal_scrolls_inside_the_card_without_skipping_mask_checks(self):
        area = node('', scrollable='true', bounds='[10,100][710,1100]')
        delete = node('Удалить подписку')
        summary = node('Скопировать сводку без личных данных')
        self.screens.return_value = [[area], [area, summary, delete]]
        self.assertIs(lab.screen('Удалить подписку', 'Скопировать сводку без личных данных',
                                 scroll=True), delete)
        self.shell.assert_called_once_with('input swipe 360 900 360 300 500')
        self.shell.reset_mock()
        self.screens.return_value = [[area, node('', hint=lab.NEXT_URL)], [delete, summary]]
        with self.assertRaisesRegex(Failure, 'exposed'):
            lab.screen('Удалить подписку', 'Скопировать сводку без личных данных', scroll=True)
        self.shell.assert_not_called()

    def test_hidden_delete_stops_scrolling_without_tapping(self):
        area = node('', scrollable='true', bounds='[0,100][720,1200]')
        self.screens.return_value = [[area]] * 7
        with self.assertRaisesRegex(Failure, 'Missing management control'):
            lab.screen('Удалить подписку', scroll=True)
        self.assertEqual(self.shell.call_count, 4)
        self.tap.assert_not_called()

    def test_menu_without_tooltip_must_be_unique_and_aligned(self):
        row = node('South004', bounds='[10,100][300,200]')
        attrs = {'class': 'android.widget.Button', 'clickable': 'true', 'enabled': 'true'}
        other = node('', bounds='[240,201][280,241]', **attrs)
        target = node('', bounds='[240,130][280,170]', **attrs)
        self.assertIs(lab.server_menu([row, other, target], row), target)
        for buttons in ([other], [target, target]):
            with self.assertRaisesRegex(Failure, 'one server menu'):
                lab.server_menu(buttons, row)

    def test_rejects_old_membership_and_missing_exclusion(self):
        self.store.return_value = dict(profiles=self.rows[:3], subscriptions=[self.source])
        with self.assertRaisesRegex(Failure, 'hidden'):
            lab.saved(3, hidden=True)
        self.rows[0]['subscriptionId'] = 'old'
        with self.assertRaisesRegex(Failure, 'replacement'):
            lab.saved(3)

    def test_unchanged_card_and_timestamp_are_not_a_refresh(self):
        labels = ('Обновить', lab.TITLE, 'Серверы · 3', lab.HIDDEN, lab.RESTORE)
        self.screens.side_effect = lambda **kwargs: [list(map(node, labels))]
        self.store.return_value = dict(subscriptions=[self.source])
        self.tap.side_effect = lambda _: self.server.steps.pop()
        with self.assertRaisesRegex(Failure, 'committed'):
            lab.refresh(self.server, 'feed', self.rows, self.source, hidden=True)

    def test_approval_requires_unchanged_preview(self):
        self.enterContext(patch.dict(lab.FULL, snapshot=Mock(side_effect=['old', 'changed'])))
        self.enterContext(patch.dict(lab.HTTPS, hide_keyboard=Mock()))
        self.enterContext(patch.object(lab, 'ui', return_value='Подписки'))
        self.enterContext(patch.object(lab, 'control', return_value={'focused': 'true'}))
        self.enterContext(patch.object(lab, 'screen', side_effect=lambda *labels: labels[0]))
        self.tap.side_effect = lambda text: self.server.steps.pop() if text == 'Проверить' else None
        with self.assertRaisesRegex(Failure, 'Preview modified'):
            lab.replace(self.server, 'feed')
        self.assertNotIn('Заменить', [args[0][0] for args in self.tap.call_args_list])

    @contextmanager
    def peer(self, agent, *, steps):
        self.assertEqual(agent, 'Velum/0.2')
        self.server.steps = steps
        yield self.server
        lab.consumed(self.server)

    def test_management_flow(self):
        self.enterContext(patch.dict(lab.HTTPS, install_lab=Mock(), local_provider=self.peer,
                                     import_url=lambda: self.fetch('/velum', 2),
                                     hide_keyboard=Mock(), wait_subscription=Mock()))
        self.enterContext(patch.dict(lab.FULL, snapshot=Mock(return_value=([], {'id': 'old'}))))
        self.enterContext(patch.dict(lab.UPGRADE, guard=Mock()))
        self.enterContext(patch.object(lab, 'ui', return_value='Подписки'))
        self.enterContext(patch.object(lab, 'control', return_value={'focused': 'true'}))
        sleep = self.enterContext(patch.object(lab.time, 'sleep'))
        screen = lab.screen
        restore = node(lab.RESTORE)

        def locate(*labels, **kwargs):
            if labels[0] == lab.RESTORE:
                # The first snapshot exposes a covered button. Only tap the
                # new node after the refresh feedback has cleared.
                sleep.assert_called_once_with(9)
                return screen(*labels, **kwargs)
            elif labels[0] == 'Обновить' and lab.RESTORE_NOTICE in kwargs.get('absent', ()):
                sleep.assert_called_with(5)
            elif labels[0] == 'Нет подписок':
                return screen(*labels, **kwargs)
            elif labels[0] == 'Удалить подписку':
                sleep.assert_called_with(9)
            return 'Действия с сервером' if kwargs.get('menu') else labels[0]

        self.enterContext(patch.object(lab, 'screen', side_effect=locate))
        self.shell.return_value = b'{"profiles":[],"subscriptions":[]}'
        card = list(map(node, ('Обновить', lab.TITLE, 'Серверы · 3', lab.HIDDEN)))
        self.screens.side_effect = [
            [list(map(node, ('Обновить', 'VelumLab', 'Серверы · 3', lab.HIDDEN, lab.RESTORE)))],
            [card + [node(lab.RESTORE), node(lab.REFRESH_NOTICE + '\nСводка')],
             card + [restore]],
            [list(map(node, ('Обновить', 'VelumLab', 'Серверы · 4')))],
            [list(map(node, ('Нет подписок', 'Добавить', 'Вставить ссылку', 'Сканировать QR-код')))]]
        hidden = dict(self.source, hiddenServers=['digest'])
        filtered = dict(hidden, lastUpdated='t2', importSummary=lab.FILTERED)
        reset = dict(self.source, lastUpdated='t2', importSummary=lab.FILTERED)
        restored = dict(self.source, lastUpdated='t3')
        states = iter([(4, self.source), (3, hidden), (3, filtered), (3, filtered), (3, reset),
                       (4, restored), (4, restored), (4, restored), (4, restored)])

        def read(selected, count):
            size, sub = next(states)
            self.assertEqual((selected, count), (0, size))
            return dict(profiles=self.rows[:size], subscriptions=[sub])

        self.store.side_effect = read
        self.tap.side_effect = lambda label: (
            self.fetch('/velum2', 4) if label in ('Проверить', 'Обновить') else None)
        lab.run(Namespace(disposable=True, software_rendering=True))
        self.shell.assert_any_call(
            'am start -W -n app.velum/.MainActivity --ez enable-software-rendering true '
            '--ez enable-impeller false', timeout=45)
        self.assertIsNone(next(states, None))
        self.assertEqual([args[0][0] for args in self.tap.call_args_list], [
            'Подписки', 'Изменить', 'Ссылка подписки', 'Изменить ссылку', {'focused': 'true'},
            'Проверить', 'Заменить', 'Серверы · 4', {'focused': 'true'}, 'Действия с сервером',
            'Удалить', 'Скрыть при обновлениях', 'Обновить', restore, 'Обновить',
            'Удалить подписку', 'Отмена', 'Удалить подписку', 'Удалить'])

    def fetch(self, path, count):
        self.assertIs(self.server.RequestHandlerClass, lab.FULL['Provider'])
        self.assertEqual(self.server.expected_path, path)
        (status, data, encoding), = self.server.steps
        self.assertEqual((status, encoding, len(json.loads(data))), (200, None, count))
        self.server.steps.pop()


if __name__ == '__main__':
    unittest.main()
