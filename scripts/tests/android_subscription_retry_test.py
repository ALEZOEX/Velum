"""Offline regression checks for Android manual Xray recovery after discovery fails."""
import base64
import hashlib
import importlib.util
from pathlib import Path
from types import SimpleNamespace
import unittest
from unittest.mock import Mock, patch
from xml.etree.ElementTree import Element


spec = importlib.util.spec_from_file_location(
    'retry_lab', Path(__file__).resolve().parents[1] / 'test-android-subscription-retry.py')
lab = importlib.util.module_from_spec(spec)
spec.loader.exec_module(lab)
Failure = lab.LAB['Failure']


def node(label, **attrs):
    return Element('node', {'content-desc': label, 'enabled': 'true',
                            'bounds': '[10,100][80,150]', **attrs})


class RetryTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.short, cls.full, _ = lab.EXPANDED['responses']()

    def setUp(self):
        self.enterContext(patch('subprocess.Popen', side_effect=AssertionError('Offline only')))
        self.enterContext(patch('socket.socket', side_effect=AssertionError('No real sockets')))

    def test_requires_disposable(self):
        with self.assertRaisesRegex(Failure, 'disposable'):
            lab.run(SimpleNamespace(disposable=False))

    def test_secret_in_any_attribute_fails_without_echoing_it(self):
        for value in (lab.CANARY, lab.HTTPS['URL'], 'VLESS://user', lab.PRIVATE[-1]):
            with self.subTest(value=value):
                screens = [[node('Loading', hint=value)], [node(lab.RETRY)]]
                with patch.dict(lab.X, app_screens=lambda **kw: screens):
                    with self.assertRaises(Failure) as failure:
                        lab.screen(lab.RETRY)
                    self.assertNotIn(value, str(failure.exception))

    def test_requires_unambiguous_action_and_reason_together(self):
        for screens in ([[node(lab.RETRY)], [node(lab.REASON)]],
                        [[node(lab.RETRY), node(lab.RETRY), node(lab.REASON)]]):
            with patch.dict(lab.X, app_screens=lambda **kw: screens), self.assertRaises(Failure):
                lab.screen(lab.RETRY, lab.REASON)

    def simulate(self, fault=None, *, after_notice=False):
        server = SimpleNamespace(steps=[self.short, lab.FAULT], unexpected=False)
        taps = []
        links = base64.b64decode(self.short[1], validate=True).decode().splitlines()
        rows = [dict(uri=links[i % 4].replace(f'front{i % 4 + 1}.', f'front{i + 1}.'))
                for i in range(193)]
        members = [hashlib.sha256(row['uri'].split('#')[0].encode()).hexdigest() for row in rows]
        notice = [node('Импортировано 4 из 4. Пропущено дублей 0.\n'
                       'Список Xray не принят. Подписка вернула HTTP 503.'),
                  node('Проверить полный список'), node('North001'), node('Подключить VPN')]
        if fault == 'wrong home':
            notice.pop()
        compare = 'Сравнить с полным списком Xray'
        card = [node(compare), node(lab.REASON if fault != 'silent' else 'Обновлено')]
        screens = iter([
            notice,
            *([[node('Подписки'), node('North001'), node('Подключить VPN')],
               [node('Ссылка подписки'), node('Серверы · 4'), node(lab.HTTPS['TITLE'])],
               card] if after_notice else []),
            [node('Проверить ответ'), node(lab.REASON)],
            [node('Полный список Xray')],
            [node('Проверить')],
            [node('Ранее — 4 · Получено — 193\nК импорту — 193 · Дубликаты — 0\n'
                  'С SNI — 193\nTCP — 97 · XHTTP — 96\nФормат — JSON Xray')],
            [node('Сохранить')],
            *([[node('VPN'), node('Проверить ответ подписки')]] if after_notice else []),
            [node('Серверы'), node('North001'), node('Подключить VPN')],
            [node('Авто'), node('Профилей 191 · VelumLab'), node('Профилей 193  ·  TCP-адресов 1')],
        ])

        def initial():
            self.assertIs(server.RequestHandlerClass, lab.EXPANDED['FULL']['AutomaticProvider'])
            self.assertEqual(server.steps.pop(0), self.short)
            self.assertEqual(server.steps.pop(0), (503, lab.CANARY.encode(), None))

        def tap(target):
            label = target.get('content-desc')
            taps.append(label)
            if label in (lab.RETRY, compare):
                self.assertEqual(server.steps, [])
                server.unexpected = fault == 'automatic'
            if label == 'Проверить':
                self.assertEqual(server.steps.pop(0), self.full)
            if label == 'Сохранить':
                self.assertEqual(server.steps, [])
                server.unexpected = fault == 'refetch'

        def snapshot(selected, count, expected_format='xray'):
            self.assertEqual(selected, 0)
            if 'Сохранить' not in taps:
                self.assertEqual((count, expected_format), (4, 'encodedLinks'))
                early = fault == 'early' and 'Проверить' in taps
                return rows[:4], dict(id='source', lastUpdated='new' if early else 'old',
                                      fullXray=fault == 'pinned')
            self.assertEqual((count, expected_format), (193, 'xray'))
            auto = members[:191]
            if fault == 'wrong member':
                auto[-1] = members[-1]
            lost = fault == 'lost restart' and restart.called
            return rows, dict(id='source', lastUpdated='new', fullXray=not lost, autoTransports=auto)

        restart = Mock()
        with (patch.object(lab, 'shell'), patch.object(lab, 'tap', side_effect=tap),
              patch.dict(lab.X, app_screens=lambda **kw: [next(screens, [])]),
              patch.dict(lab.HTTPS, submit_url=initial, snapshot=snapshot),
              patch.dict(lab.UPGRADE, guard=lambda **kw: None, launch=restart)):
            lab.exercise(server, self.short, self.full, after_notice=after_notice)
            restart.assert_called_once_with('North001')
        return taps

    def test_explicit_retry_then_save(self):
        self.assertEqual(self.simulate(), ['Проверить полный список', 'Проверить',
                                           'Сохранить', 'Серверы'])

    def test_expired_notice_leaves_a_manual_action_on_the_source(self):
        self.assertEqual(self.simulate(after_notice=True),
                         ['Подписки', 'Сравнить с полным списком Xray', 'Проверить',
                          'Сохранить', 'VPN', 'Серверы'])
        for fault in ('silent', 'automatic', 'lost restart', 'wrong home'):
            with self.subTest(fault=fault), self.assertRaises(Failure):
                self.simulate(fault, after_notice=True)

    def test_unexpected_requests_early_writes_and_wrong_group_fail(self):
        for fault, message in [('automatic', 'HTTPS'), ('refetch', 'HTTPS'), ('early', 'Preview'),
                               ('pinned', 'settings'), ('wrong member', 'Auto group')]:
            with self.subTest(fault=fault), self.assertRaisesRegex(Failure, message):
                self.simulate(fault)


if __name__ == '__main__':
    unittest.main()
