"""Offline regression checks for the truncated gzip Android lab."""
import argparse
import gzip
import importlib.util
import json
from pathlib import Path
import runpy
from types import SimpleNamespace
import unittest
from unittest.mock import Mock, call, patch
import zlib


spec = importlib.util.spec_from_file_location(
    'truncated_lab', Path(__file__).resolve().parents[1] / 'test-android-subscription-truncated.py')
lab = importlib.util.module_from_spec(spec)
spec.loader.exec_module(lab)
Failure = lab.LAB['Failure']
store = runpy.run_path(str(Path(__file__).with_name('android_subscription_schedule_test.py')))['store']


class TruncatedTests(unittest.TestCase):
    def setUp(self):
        self.enterContext(patch('subprocess.Popen', side_effect=AssertionError('Offline only')))
        self.enterContext(patch('socket.socket', side_effect=AssertionError('No real sockets')))
        self.enterContext(patch('builtins.print'))
        self.full, self.truncated = lab.responses()
        self.server = SimpleNamespace(steps=[self.full], agent='Velum/0.2', unexpected=False)
        self.requests = []
        self.state = store()
        self.sub = self.state['subscriptions'][0]
        self.sub['importFormat'] = 'links'
        self.shell = self.enterContext(patch.object(lab, 'shell', side_effect=self.command))
        for func in (lab.X['check_store'], lab.MANUAL['SCHEDULE']['stop']):
            self.enterContext(patch.dict(func.__globals__, shell=self.shell))
        self.card = ['VelumLab', 'Серверы · 188', 'Обновить', 'Обновлено 26.12 20:42',
                     'Формат ответа · Ссылки', 'Распознано записей в ответе провайдера · 188',
                     'Импортировано 188. Пропущено дублей 0.']
        self.enterContext(patch.dict(lab.X, select_by_sni=self.select,
                                     app_screens=lambda **kw: [[{'content-desc': '\n'.join(self.card)}]]))
        self.enterContext(patch.dict(lab.HTTPS, import_url=self.request, home=Mock(),
                                     wait_subscription=Mock()))
        self.enterContext(patch.dict(lab.UPGRADE, guard=Mock(), launch=Mock()))
        self.enterContext(patch.object(lab, 'ui', return_value='Подписки'))
        self.enterContext(patch.object(lab, 'tap'))
        self.enterContext(patch.dict(lab.MANUAL, control=Mock(return_value='Обновить')))
        self.refresh = Mock(side_effect=self.request)
        self.enterContext(patch.dict(lab.MANUAL['fetch'].__globals__, tap=self.refresh))

    def command(self, cmd, **kwargs):
        self.assertNotIn('data', kwargs)
        if cmd == 'run-as app.velum cat no_backup/profiles.json':
            return json.dumps(self.state).encode()
        self.assertIn(cmd, ('am start -W -n app.velum/.MainActivity', 'am force-stop app.velum',
                            'pidof app.velum || test $? -eq 1'))
        return b''

    def select(self, current, count):
        self.assertEqual((current, count), ('North001', 188))
        self.state['selected'] = 187

    def request(self, button=None):
        request = Mock(server=self.server, path='/velum',
                       headers={'Host': '10.0.2.2:19443', 'User-Agent': 'Velum/0.2'})
        lab.HTTPS['Fixture'].do_GET(request)
        request.send_response.assert_called_once_with(200)
        body, = request.wfile.write.call_args.args
        request.send_header.assert_any_call('Content-Encoding', 'gzip')
        request.send_header.assert_any_call('Content-Length', str(len(body)))
        self.requests.append(body)
        if button:
            self.assertEqual(button, 'Обновить')
            if body == self.truncated[1]:
                self.sub['error'] = 'Сервер вернул неполный ответ подписки.'
            else:
                self.sub.update(error='', lastUpdated='2026-02-01T00:00:00.000Z')

    def exercise(self):
        lab.exercise(self.server, self.full, self.truncated)

    def test_incomplete_member_contains_two_complete_links(self):
        full, prefix = self.full[1], self.truncated[1]
        self.assertTrue(full.startswith(prefix))
        decoder = zlib.decompressobj(16 + zlib.MAX_WBITS)
        links = gzip.decompress(full).splitlines(keepends=True)
        self.assertEqual(len(links), 188)
        for row, link in zip(self.state['profiles'], links, strict=True):
            row['uri'] = link.decode().strip()
            self.assertTrue(row['uri'].endswith('#' + row['name']))
        lab.snapshot(0)
        self.assertTrue(all(row.startswith(b'vless://') and row.endswith(b'\n') for row in links))
        self.assertEqual(decoder.decompress(prefix), b''.join(links[:2]))
        self.assertFalse(decoder.eof)
        with self.assertRaises(EOFError):
            gzip.decompress(prefix)
        self.assertEqual(decoder.decompress(full[len(prefix):]), b''.join(links[2:]))
        self.assertTrue(decoder.eof)

    def test_error_restart_and_success(self):
        self.exercise()
        self.assertEqual(self.requests, [self.full[1], self.truncated[1], self.full[1]])
        lab.HTTPS['wait_subscription'].assert_any_call(
            188, notice='Сервер вернул неполный ответ подписки. Прежний список сохранён.')
        lab.UPGRADE['launch'].assert_called_once_with('South188')
        self.assertEqual(lab.MANUAL['control'].call_args_list, [call('Обновить')] * 2)

    def test_require_the_updated_card_even_if_a_success_message_is_visible(self):
        for stale in (lab.ERROR, 'Последний успешный импорт'):
            with self.subTest(stale=stale):
                self.card.extend([stale, 'Подписка обновлена. Ссылки'])
                with self.assertRaisesRegex(Failure, 'Card did not confirm'):
                    lab.wait_recovered()
                del self.card[-2:]
        self.card.remove('Обновлено 26.12 20:42')
        with self.assertRaisesRegex(Failure, 'Card did not confirm'):
            lab.wait_recovered()

    def test_shrink_warning_is_not_a_transport_failure(self):
        def shrink(button):
            self.request(button)
            self.sub['error'] = lab.MANUAL['ERROR']

        self.refresh.side_effect = shrink
        with self.assertRaisesRegex(Failure, 'subscription status'):
            self.exercise()

    def test_reject_changed_last_success(self):
        def change(button):
            self.request(button)
            self.sub['lastUpdated'] = 'changed'

        self.refresh.side_effect = change
        with self.assertRaisesRegex(Failure, 'changed saved data'):
            self.exercise()

    def test_reject_lost_selection_after_restart(self):
        lab.UPGRADE['launch'].side_effect = lambda _: self.state.update(selected=0)
        with self.assertRaisesRegex(Failure, 'count or selection'):
            self.exercise()

    def test_reject_stale_recovery(self):
        original = self.sub['lastUpdated']

        def stale(button):
            self.request(button)
            self.sub['lastUpdated'] = original

        self.refresh.side_effect = stale
        with self.assertRaisesRegex(Failure, 'new success'):
            self.exercise()

    def test_disposable_and_isolation_required_before_install(self):
        with self.assertRaisesRegex(Failure, 'disposable'):
            lab.run(argparse.Namespace(disposable=False))
        with patch.dict(lab.LAB, isolation=Mock(side_effect=Failure('not isolated'))):
            with self.assertRaisesRegex(Failure, 'not isolated'):
                lab.run(argparse.Namespace(disposable=True))
        self.shell.assert_not_called()


if __name__ == '__main__':
    unittest.main()
