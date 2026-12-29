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


def import_form(*, busy=False):
    # At 360x640 the preview heading has scrolled away, but the footer is pinned.
    field = node('', text='' if busy else lab.HTTPS['URL'], focused='true', focusable='true',
                 bounds='[36,40][324,96]',
                 **{'class': 'android.view.View' if busy else 'android.widget.EditText'})
    return [field, node('Вставить'), node('Файл'), node('QR из файла'),
            node('Название (опционально)'), node('', **{'class': 'android.widget.EditText'}),
            node('Добавление...' if busy else 'Добавить провайдера',
                 enabled='false' if busy else 'true', bounds='[36,464][324,512]'),
            node('Отмена')]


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
        for value, category in [(lab.CANARY, 'canary'), (lab.HTTPS['URL'], 'URL'),
                                ('VLESS://user', 'payload'), (lab.PRIVATE[-1], 'UUID')]:
            with self.subTest(value=value):
                screens = [[node('Loading', hint=value + '?secret=credentials')], [node(lab.RETRY)]]
                with patch.dict(lab.X, app_screens=lambda **kw: screens):
                    with self.assertRaises(Failure) as failure:
                        lab.screen(lab.RETRY)
                    self.assertEqual(str(failure.exception),
                                     f'Private fixture data exposed in Android UI (result, hint, {category})')

    def test_only_the_submitted_field_is_expected_during_import(self):
        notice = [node(lab.RETRY), node(lab.REASON), node(lab.COUNTS),
                  node('North001'), node('Подключить VPN')]
        for busy in (False, True):
            form = import_form(busy=busy)
            with self.subTest(busy=busy), patch.dict(
                    lab.X, app_screens=lambda **kw: [form, notice]):
                self.assertIs(lab.import_notice(), notice[0])
            with patch.dict(lab.X, app_screens=lambda **kw: [form]):
                with self.assertRaisesRegex(Failure, 'Missing retry'):
                    lab.import_notice()
                if not busy:
                    with self.assertRaisesRegex(Failure, 'Private fixture'):
                        lab.screen(lab.RETRY)

    def test_submission_permanently_ends_the_url_exception(self):
        leaked = import_form(busy=True)
        leaked[0].set('text', lab.HTTPS['URL'])
        editable = import_form()
        mixed = editable + [node('Добавление...')]
        for frames in ([leaked], [mixed], [import_form(busy=True), editable]):
            with self.subTest(count=len(frames)), patch.dict(lab.X, app_screens=lambda **kw: frames):
                with self.assertRaisesRegex(Failure, 'Private fixture'):
                    lab.import_notice()

    def test_other_attributes_fields_and_partial_results_still_fail(self):
        url = lab.HTTPS['URL']
        for index, key, value in [(0, 'hint', lab.CANARY), (0, 'content-desc', url),
                                  (0, 'text', url + '?extra'), (1, 'hint', 'vless://payload'),
                                  (5, 'text', url), (6, 'hint', lab.PRIVATE[-1])]:
            form = import_form()
            form[index].set(key, value)
            with self.subTest(index=index, key=key), patch.dict(
                    lab.X, app_screens=lambda **kw: [form]):
                with self.assertRaisesRegex(Failure, 'Private fixture') as error:
                    lab.import_notice()
                self.assertNotIn(value, str(error.exception))
        for index, key, value in [(0, 'focusable', 'false'), (0, 'enabled', 'false'),
                                  (0, 'class', 'android.view.View'), (1, 'content-desc', ''),
                                  (6, 'content-desc', '')]:
            form = import_form()
            form[index].set(key, value)
            with self.subTest(index=index, key=key), patch.dict(
                    lab.X, app_screens=lambda **kw: [form]):
                with self.assertRaisesRegex(Failure, 'Private fixture'):
                    lab.import_notice()
        with patch.dict(lab.X, app_screens=lambda **kw: [[node('North001')], import_form()]):
            with self.assertRaisesRegex(Failure, 'Private fixture'):
                lab.import_notice()
        for label in (lab.RETRY, lab.REASON, lab.COUNTS, 'North001', 'Подключить VPN'):
            with self.subTest(label=label), patch.dict(
                    lab.X, app_screens=lambda **kw: [import_form() + [node(label)]]):
                with self.assertRaisesRegex(Failure, 'Private fixture'):
                    lab.import_notice()

    def test_failed_notice_reports_only_presence_bits_not_ui_text(self):
        screens = [[node(lab.RETRY), node('other user data')],
                   [node(lab.REASON), node(lab.COUNTS), node('another name')]]
        with patch.dict(lab.X, app_screens=lambda **kw: screens), self.assertRaises(Failure) as failure:
            lab.import_notice()
        self.assertEqual(str(failure.exception),
                         'Missing retry notice (action/reason/count/selected/power): 01100,10000')

    def test_merged_notice_is_diagnostic_only(self):
        frames = [[node('Скрыть результат импорта'), node(lab.REASON + ' ' + lab.COUNTS),
                   node('private-marker ' + lab.RETRY), *map(node, lab.NOTICE[-2:])]]
        with patch.dict(lab.X, app_screens=lambda **kw: frames), patch('builtins.print') as output, \
                self.assertRaisesRegex(Failure, '00011$'):
            lab.import_notice()
        self.assertIn('00011/1111111', str(output.call_args_list))
        self.assertNotIn('private-marker', str(output.call_args_list))

    def test_counts_only_home_cannot_be_combined_with_a_later_action(self):
        home = [node(lab.HTTPS['FIRST']), node('Подключить VPN')]
        frames = [import_form(), home, [node(lab.COUNTS), *home]]
        with patch.dict(lab.X, app_screens=lambda **kw: frames):
            with self.assertRaisesRegex(Failure, '00000,00011,00111$'):
                lab.import_notice()
            frames.append([node(lab.RETRY), node(lab.REASON), *home])
            with self.assertRaisesRegex(Failure, '00111,11011$'):
                lab.import_notice()
            frames.append([node(lab.RETRY), node(lab.COUNTS + '\n' + lab.REASON), *home])
            self.assertIs(lab.import_notice(), frames[-1][0])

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
        saved = node('Проверенный список серверов сохранён.')
        vpn = node('VPN', bounds='[12,508][96,580]')
        review = node('Проверить ответ подписки')
        screens = iter([
            import_form(), notice,
            *([[node('Подписки'), node('North001'), node('Подключить VPN')],
               [node('Ссылка подписки'), node('Серверы · 4'), node(lab.HTTPS['TITLE'])],
               card] if after_notice else []),
            [node('Проверить ответ'), node(lab.REASON)],
            *([[node('Подписки'), node('North001'), node('Подключить VPN')],
               [node('Ссылка подписки'), node('Серверы · 4'), node(lab.HTTPS['TITLE'])],
               [review if fault == 'lost comparison' else node(compare)],
               [node('Проверить ответ')]] if after_notice else []),
            [node('Полный список Xray')],
            [node('Проверить')],
            *([[node('Проверить'), node('private-marker')], [node('Проверяем…')],
               [node(lab.SUMMARY[0])], list(map(node, lab.SUMMARY[1:]))]
              if fault == 'split preview' else [[node('Ранее — 4 · Получено — 193\nК импорту — 193 · Дубликаты — 0\n'
                  'С SNI — 193\nTCP — 97 · XHTTP — 96\nФормат — JSON Xray')]]),
            [node('Сохранить')],
            *([[node('VPN'), review, saved], [vpn, review]] if after_notice else []),
            [node('Серверы'), node('North001'), node('Подключить VPN')],
            [node('Авто'), node('Профилей 191 · VelumLab'), node('Профилей 193  ·  TCP-адресов 1')],
        ])

        def initial():
            self.assertIs(server.RequestHandlerClass, lab.EXPANDED['FULL']['AutomaticProvider'])
            self.assertEqual(server.steps.pop(0), self.short)
            self.assertEqual(server.steps.pop(0), (503, lab.CANARY.encode(), None))
            server.unexpected = fault == 'extra discovery'

        def tap(target):
            label = target.get('content-desc')
            taps.append(label)
            if label == 'VPN':
                self.assertIs(target, vpn, 'Navigated before the save notice cleared')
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
            lost = fault == 'lost restart' and restart.call_count > int(after_notice)
            return rows, dict(id='source', lastUpdated='new', fullXray=not lost, autoTransports=auto)

        restart = Mock()
        with (patch.object(lab, 'shell', return_value=b''), patch.object(lab, 'tap', side_effect=tap),
              patch.dict(lab.X, app_screens=lambda **kw: screens),
              patch.dict(lab.HTTPS, submit_url=initial, snapshot=snapshot),
              patch.dict(lab.UPGRADE, guard=lambda **kw: None, launch=restart)):
            lab.exercise(server, self.short, self.full, after_notice=after_notice)
            self.assertEqual(restart.call_count, 1 + int(after_notice))
            restart.assert_called_with('North001')
        return taps

    def test_explicit_retry_then_save(self):
        self.assertEqual(self.simulate(), ['Проверить полный список', 'Проверить',
                                           'Сохранить', 'Серверы'])

    def test_expired_notice_leaves_a_manual_action_on_the_source(self):
        self.assertEqual(self.simulate(after_notice=True),
                         ['Подписки', 'Сравнить с полным списком Xray',
                          'Подписки', 'Сравнить с полным списком Xray',
                          'Проверить', 'Сохранить', 'VPN', 'Серверы'])
        for fault in ('silent', 'automatic', 'lost restart', 'wrong home', 'lost comparison',
                      'extra discovery'):
            with self.subTest(fault=fault), self.assertRaises(Failure):
                self.simulate(fault, after_notice=True)

    def test_card_preview_timeout_reports_only_safe_state_without_retapping(self):
        with patch('builtins.print') as output, self.assertRaisesRegex(Failure, 'Missing retry control'):
            self.simulate('split preview', after_notice=True)
        log = str(output.call_args_list)
        self.assertIn('Readable preview frames: 9', log)
        self.assertIn('000001111000,000010000000,000100000000,001000000000', log)
        self.assertIn('Preview fixture pending=0 unexpected=0', log)
        self.assertNotIn('private-marker', log)

    def test_unexpected_requests_early_writes_and_wrong_group_fail(self):
        for fault, message in [('automatic', 'HTTPS'), ('refetch', 'HTTPS'), ('early', 'Preview'),
                               ('pinned', 'settings'), ('wrong member', 'Auto group')]:
            with self.subTest(fault=fault), self.assertRaisesRegex(Failure, message):
                self.simulate(fault)


if __name__ == '__main__':
    unittest.main()
