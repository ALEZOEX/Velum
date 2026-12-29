"""Offline checks for the disposable full Xray HTTPS scenario."""
import base64
from contextlib import nullcontext
from copy import deepcopy
import importlib.util
from io import BytesIO
import json
from pathlib import Path
from types import SimpleNamespace
import unittest
from unittest.mock import Mock, call, patch
from urllib.parse import parse_qs, urlsplit


spec = importlib.util.spec_from_file_location(
    'full_lab', Path(__file__).resolve().parents[1] / 'test-android-full-xray.py')
lab = importlib.util.module_from_spec(spec)
spec.loader.exec_module(lab)
Failure = lab.LAB['Failure']


class SourceScrollTests(unittest.TestCase):
    def test_swipe_uses_the_app_viewport_and_never_targets_an_ambiguous_list(self):
        labels = lambda n: n.get('lines', [])
        title = dict(lines=[lab.HTTPS['TITLE']], enabled='true', bounds='[82,200][226,240]')
        action = dict(lines=['Обновить'], enabled='true', bounds='[60,280][660,392]')
        region = dict(scrollable='true', bounds='[0,140][720,1040]')
        keyboard = dict(scrollable='true', bounds='[0,1040][720,1280]')
        with patch.dict(lab.X, label_lines=labels), patch.object(lab, 'shell') as shell:
            lab.reveal_details([title, action, region, keyboard])
            shell.assert_called_once_with('input swipe 360 890 360 220 600')
            shell.reset_mock()
            for others in ([], [keyboard], [region, region], [dict(region, bounds='bad')]):
                with self.subTest(others=others), self.assertRaises(Failure):
                    lab.reveal_details([title, action, *others])
            shell.assert_not_called()


class FullTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.first, cls.full = lab.responses()

    def setUp(self):
        self.enterContext(patch('subprocess.Popen', side_effect=AssertionError('Offline only')))
        self.enterContext(patch('socket.socket', side_effect=AssertionError('No real sockets')))
        self.enterContext(patch('builtins.print'))
        self.server = SimpleNamespace(steps=[self.first], unexpected=False,
                                      agent=lab.HTTPS['DEFAULT_AGENT'])
        self.paths = []
        self.bodies = []
        self.shell = self.enterContext(patch.object(lab, 'shell', return_value=b''))
        self.enterContext(patch.object(lab, 'control', side_effect=self.control))
        self.enterContext(patch.object(lab, 'ui', side_effect=lambda name, *a, **k: name))
        self.enterContext(patch.object(lab, 'tap', side_effect=self.tap))
        self.enterContext(patch.dict(lab.HTTPS, import_url=lambda: self.request('/velum'),
                                     wait_subscription=Mock(), home=Mock(),
                                     refresh=lambda *_: self.request('/velum?format=xray')))
        self.enterContext(patch.dict(lab.UPGRADE, guard=Mock(), launch=Mock()))
        before = ([1, 2, 3, 4], dict(id='fixture', lastUpdated=1))
        saved = (list(range(1, 188)), dict(id='fixture', lastUpdated=2, fullXray=True))
        updated = (saved[0], dict(saved[1], lastUpdated=3))
        self.states = [before, before, saved, saved, saved, updated, updated]
        self.enterContext(patch.dict(lab.HTTPS, snapshot=Mock(side_effect=self.states)))
        self.card = [lab.HTTPS['TITLE'], 'Серверы · 187', 'Обновить',
                     'Источник · полный список Xray', 'Формат ответа · JSON Xray',
                     'Распознано записей в ответе провайдера · 187',
                     'Импортировано 187. Пропущено дублей 0.', 'Обновлено 27.12 12:00']
        self.screens = Mock(return_value=[self.card])
        self.swipe = self.enterContext(patch.object(lab, 'reveal_details'))
        self.enterContext(patch.dict(lab.X, app_screens=self.screens, label_lines=lambda line: [line]))

    def request(self, path):
        self.paths.append(path)
        request = Mock(spec=lab.Provider, wfile=Mock(), server=self.server, path=path, headers={
            'Host': urlsplit(lab.HTTPS['URL']).netloc, 'User-Agent': self.server.agent})
        lab.Provider.do_GET(request)
        if not request.send_error.called:
            self.bodies.append(request.wfile.write.call_args.args[0])
        return request

    def control(self, *lines):
        if not lines:
            return {'focused': 'true'}
        if lines == ('Полный список Xray',):
            return {'enabled': 'true', 'bounds': '[0,200][200,400]', 'label': lines[0]}
        if lines == lab.SUMMARY:
            return {'enabled': 'true', 'bounds': '[0,300][200,500]'}
        return lines[0]

    def tap(self, target):
        if target == 'Проверить':
            self.request('/velum?format=xray')

    def test_requires_disposable(self):
        with self.assertRaisesRegex(Failure, 'disposable'):
            lab.run(SimpleNamespace(disposable=False))

    def test_full_response_includes_separate_auto_and_two_sources(self):
        self.assertGreater(len(self.full[1]), 1024 * 1024)
        own = json.loads(self.first[1])
        auto, *rows = json.loads(self.full[1])
        self.assertEqual(len(own), 4)
        self.assertEqual(len(rows), 187)
        self.assertEqual(auto['remarks'], 'Авто')
        self.assertEqual(auto['routing']['balancers'][0]['selector'], ['own-', 'partner-'])
        self.assertTrue(auto['observatory'])
        self.assertEqual(len(auto['outbounds']), 187)
        for i, row in enumerate(rows):
            self.assertTrue(row['routing']['rules'] and row['dns']['servers'])
            proxy = row['outbounds'][0]
            if i < 4:
                self.assertEqual(own[i], dict(remarks=row['remarks'], outbounds=[proxy]))
            tag = 'own' if i < 4 else 'partner'
            self.assertEqual(auto['outbounds'][i], dict(proxy, tag=f'{tag}-{i+1:03}'))

    def test_approval_sni_restart_refresh(self):
        lab.exercise(self.server, self.full)
        self.assertEqual(self.paths, ['/velum', '/velum?format=xray', '/velum?format=xray'])
        self.assertEqual(self.bodies, [self.first[1], self.full[1], self.full[1]])
        self.assertEqual(lab.HTTPS['snapshot'].call_args_list,
                         [call(0, 4)] * 2 + [call(0, 187)] + [call(185, 187)] * 4)
        lab.UPGRADE['launch'].assert_called_once_with('South186')
        self.shell.assert_any_call('input text front186.invalid && input keyevent ENTER')
        actions = [c.args[0] if isinstance(c.args[0], str) else c.args[0].get('label')
                   for c in lab.tap.call_args_list]
        self.assertEqual([name for name in actions if name in
                          ('Полный список Xray', 'Проверить', 'Сохранить')],
                         ['Полный список Xray', 'Проверить', 'Сохранить'])

    def setup_automatic(self, paths=('/velum', '/velum?format=xray')):
        def provider(agent, *, steps):
            self.assertEqual(agent, lab.HTTPS['DEFAULT_AGENT'])
            self.server.steps = steps
            self.server.unexpected = False
            return nullcontext(self.server)

        def paste():
            for path in paths:
                handler = object.__new__(self.server.RequestHandlerClass)
                handler.server = self.server
                handler.headers = {'User-Agent': self.server.agent, 'Host': '10.0.2.2:19443'}
                handler.path, handler.wfile = path, BytesIO()
                handler.request_version = 'HTTP/1.1'
                handler.requestline = f'GET {path} HTTP/1.1'
                handler.command = 'GET'
                handler.do_GET()
                self.bodies.append(handler.wfile.getvalue().split(b'\r\n\r\n', 1))

        self.enterContext(patch.dict(lab.HTTPS, local_provider=provider, import_url=paste))
        rows = [{'uri': link} for link in lab.initial_links(self.first)]
        lab.HTTPS['snapshot'].side_effect = None
        lab.HTTPS['snapshot'].return_value = rows, {'fullXray': True}
        return rows

    def test_automatic_paste_uses_two_requests_and_shows_full_count(self):
        self.setup_automatic()
        lab.automatic(self.first, self.full)
        (headers, body), (full_headers, full) = self.bodies
        self.assertIn(b'profile-title: VelumLab\r\n', headers + b'\r\n')
        self.assertIn(b'Content-Type: text/plain', headers)
        self.assertIn(b'Content-Type: application/json', full_headers)
        self.assertEqual(full, self.full[1])
        links = base64.b64decode(body, validate=True).decode().splitlines()
        self.assertEqual(len(links), 4)
        for link, row in zip(links, json.loads(self.first[1]), strict=True):
            uri = urlsplit(link)
            self.assertEqual(uri.scheme, 'vless')
            self.assertEqual(uri.fragment, row['remarks'])
            self.assertEqual(uri.netloc, '00000000-0000-4000-8000-000000000001@192.0.2.1:443')
            self.assertEqual(uri.path, '')
            stream = row['outbounds'][0]['streamSettings']
            security = stream['security']
            config = stream[security + 'Settings']
            expected = {'type': [stream['network']], 'security': [security],
                        'encryption': ['none'], 'sni': [config['serverName']]}
            if security == 'reality':
                expected.update(fp=['chrome'], pbk=[config['publicKey']], sid=['abcd'])
            else:
                expected.update(path=['/stream'], host=['edge.invalid'], mode=['stream-up'])
            self.assertEqual(parse_qs(uri.query), expected)
        lab.HTTPS['snapshot'].assert_called_once_with(0, 187)
        lab.HTTPS['wait_subscription'].assert_called_once_with(187)
        lab.tap.assert_called_once_with('Подписки')
        lab.UPGRADE['guard'].assert_called_once_with(installed=True)

    def test_refresh_retries_discovery_and_preserves_a_selected_xhttp(self):
        rows = self.setup_automatic()
        choose = Mock()
        self.enterContext(patch.dict(lab.X, select_by_sni=choose))
        refresh = Mock(side_effect=lambda *_: lab.HTTPS['import_url']())
        self.enterContext(patch.dict(lab.HTTPS, refresh=refresh))
        saved = (rows, dict(id='same', fullXray=True, lastUpdated=2))
        lab.HTTPS['snapshot'].side_effect = [
            (rows, dict(id='same', lastUpdated=1)), saved, saved,
        ]
        lab.automatic(self.first, self.full, existing=True)
        self.assertEqual(len(self.bodies), 4)
        self.assertIn(b'503', self.bodies[1][0].splitlines()[0])
        self.assertEqual(self.bodies[0][1], self.bodies[2][1])
        self.assertEqual(self.bodies[3][1], self.full[1])
        choose.assert_called_once_with(lab.HTTPS['FIRST'], 4)
        refresh.assert_called_once_with('South002', 4)
        self.assertEqual(lab.HTTPS['snapshot'].call_args_list,
                         [call(1, 4, expected_format='encodedLinks'), call(1, 187), call(1, 187)])
        lab.UPGRADE['launch'].assert_called_once_with('South002')

    def test_automatic_rejects_missing_reordered_repeated_or_extra_requests(self):
        raw, full = '/velum', '/velum?format=xray'
        for paths in [(raw,), (full, raw), (raw, raw), (raw, full, full), (raw, full + '&x=1')]:
            self.setup_automatic(paths)
            with self.subTest(paths=paths), self.assertRaisesRegex(Failure, 'request sequence'):
                lab.automatic(self.first, self.full)
        lab.HTTPS['snapshot'].assert_not_called()

    def test_automatic_rejects_changed_original_server(self):
        rows = self.setup_automatic()
        rows[3]['uri'] = rows[3]['uri'].replace('stream-up', 'auto')
        with self.assertRaisesRegex(Failure, 'original four'):
            lab.automatic(self.first, self.full)

    def test_strict_request_target(self):
        for path in ('/velum', '/velum?format=json', '/velum?format=xray&',
                     '/velum?format=xray&format=xray', '/velum?format=xray&extra=1'):
            with self.subTest(path=path):
                self.server.expected_path = '/velum?format=xray'
                self.server.unexpected = False
                request = self.request(path)
                request.send_error.assert_called_once_with(400)
                self.assertTrue(self.server.unexpected)
                self.assertEqual(self.server.steps, [self.first])

    def test_refresh_without_persisted_query_fails(self):
        lab.HTTPS['refresh'] = lambda *_: self.request('/velum')
        with self.assertRaisesRegex(Failure, 'request sequence'):
            lab.exercise(self.server, self.full)

    def test_fresh_card_cannot_hide_a_duplicate_stale_or_failed_result(self):
        for extra in ('Серверы · 4', 'VelumLab', 'Последний успешный импорт',
                      'Обновление не подтверждено.', 'Подписка обновлена. Ссылки'):
            self.screens.return_value = [self.card + [extra]]
            with self.subTest(extra=extra), self.assertRaises(Failure):
                lab.wait_refreshed(*self.states[2])
        for missing in self.card:
            self.screens.return_value = [[v for v in self.card if v != missing]]
            with self.subTest(missing=missing), self.assertRaises(Failure):
                lab.wait_refreshed(*self.states[2])
        lab.HTTPS['snapshot'].assert_not_called()

    def test_visible_old_summary_is_not_a_completed_refresh(self):
        self.screens.return_value = [self.card, self.card + ['Подписка обновлена. JSON Xray']]
        saved, updated = self.states[2], self.states[-1]
        lab.HTTPS['snapshot'].side_effect = [saved, updated]
        self.assertEqual(lab.wait_refreshed(*saved), updated)
        self.assertEqual(lab.HTTPS['snapshot'].call_count, 2)

    def test_scrolled_card_needs_the_entire_summary_and_a_new_timestamp(self):
        header, summary = self.card[:3], self.card[3:]
        self.screens.return_value = [header, summary[:-1], summary]
        saved, updated = self.states[2], self.states[-1]
        lab.HTTPS['snapshot'].side_effect = [updated]
        self.assertEqual(lab.wait_refreshed(*saved), updated)
        self.swipe.assert_called_once_with(header)
        self.screens.return_value = [header, ['Серверы · 4', *summary]]
        with self.assertRaisesRegex(Failure, 'Ambiguous'):
            lab.wait_refreshed(*saved)

    def test_preview_write_lost_flag_and_stale_refresh_fail(self):
        for index, key, value in ((1, 'fullXray', True), (4, 'fullXray', False),
                                  (5, 'lastUpdated', 2), (5, 'userAgent', 'changed'), (6, 'lastUpdated', 2)):
            with self.subTest(index=index):
                states = deepcopy(self.states)
                rows, sub = states[index]
                states[index] = rows, dict(sub, **{key: value})
                lab.HTTPS['snapshot'].side_effect = states
                self.server.steps = [self.first]
                with self.assertRaises(Failure):
                    lab.exercise(self.server, self.full)


if __name__ == '__main__':
    unittest.main()
