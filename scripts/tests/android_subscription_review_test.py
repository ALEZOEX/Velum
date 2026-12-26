"""Offline checks for the disposable Android subscription comparison scenario."""
import argparse
import gzip
import importlib.util
import json
from pathlib import Path
from types import SimpleNamespace
import unittest
from unittest.mock import Mock, call, patch


spec = importlib.util.spec_from_file_location(
    'review_lab', Path(__file__).resolve().parents[1] / 'test-android-subscription-review.py')
lab = importlib.util.module_from_spec(spec)
spec.loader.exec_module(lab)
Failure = lab.LAB['Failure']


class ReviewTests(unittest.TestCase):
    def setUp(self):
        self.enterContext(patch('subprocess.Popen', side_effect=AssertionError('Offline only')))
        self.enterContext(patch('socket.socket', side_effect=AssertionError('No real sockets')))
        self.enterContext(patch('builtins.print'))
        first, self.full, _ = lab.HTTPS['responses']()
        self.server = SimpleNamespace(steps=[first], agent='Velum/0.2', unexpected=False)
        self.requests = []
        self.before = ([1, 2], dict(id='fixture', lastUpdated=1))
        self.saved = (list(range(1, 189)), dict(id='fixture', lastUpdated=2))
        self.shell = self.enterContext(patch.object(lab, 'shell', return_value=b''))
        self.enterContext(patch.object(lab, 'ui', return_value='Подписки'))
        self.enterContext(patch.object(lab, 'control', side_effect=self.control))
        self.enterContext(patch.object(lab, 'tap', side_effect=self.tap))
        self.enterContext(patch.dict(lab.HTTPS, import_url=lambda: self.request('Velum/0.2'),
                                     hide_keyboard=Mock(), home=Mock(), wait_subscription=Mock()))
        self.enterContext(patch.dict(lab.UPGRADE, guard=Mock(), launch=Mock()))
        self.enterContext(patch.dict(lab.X, select_by_sni=Mock()))
        self.snapshot = self.enterContext(patch.object(lab, 'snapshot', side_effect=[
            self.before, self.before, self.before, self.before, self.before,
            self.saved, self.saved, self.saved]))

    def request(self, agent):
        request = Mock(server=self.server, path='/velum',
                       headers={'Host': '10.0.2.2:19443', 'User-Agent': agent})
        lab.HTTPS['Fixture'].do_GET(request)
        if request.send_error.called:
            return
        body, = request.wfile.write.call_args.args
        compressed = call('Content-Encoding', 'gzip') in request.send_header.call_args_list
        self.requests.append((agent, len(json.loads(gzip.decompress(body) if compressed else body)),
                              compressed))

    def control(self, *lines):
        if not lines:
            return {'focused': 'true'}
        if len(lines) == 5:
            return {'enabled': 'true', 'bounds': '[0,300][200,500]'}
        return lines[0]

    def tap(self, target):
        if target == 'Проверить':
            self.request('Fixture/1.0')

    def test_requires_disposable_before_running(self):
        with self.assertRaisesRegex(Failure, 'disposable'):
            lab.run(argparse.Namespace(disposable=False))

    def test_cancel_compare_apply_and_restart(self):
        lab.exercise(self.server, self.full)
        self.assertEqual(self.requests, [('Velum/0.2', 2, False), ('Fixture/1.0', 188, True),
                                         ('Fixture/1.0', 188, True)])
        self.assertEqual(self.snapshot.call_args_list, [call(0, 2)] + [call(1, 2)] * 4 +
                         [call(1, 188, agent='Fixture/1.0')] +
                         [call(187, 188, agent='Fixture/1.0')] * 2)
        self.assertEqual([c.args[0] for c in lab.tap.call_args_list if c.args[0] in
                          ('Проверить', 'Отмена', 'Сохранить')],
                         ['Проверить', 'Отмена', 'Проверить', 'Сохранить'])
        self.assertEqual(self.shell.call_args_list.count(call('input text Fixture/1.0')), 2)
        self.assertEqual(self.shell.call_args_list.count(call('input swipe 100 400 100 133 400')), 2)
        lab.UPGRADE['launch'].assert_called_once_with('South188')
        self.assertEqual(lab.HTTPS['wait_subscription'].call_args_list, [call(2)] * 3 + [call(188)])

    def test_stale_preview_without_a_fresh_request_fails(self):
        lab.tap.side_effect = None
        with self.assertRaisesRegex(Failure, 'request sequence'):
            lab.exercise(self.server, self.full)

    def test_approval_refetch_fails_even_if_store_looks_correct(self):
        def extra_request(target):
            self.tap(target)
            if target == 'Сохранить':
                self.request('Fixture/1.0')

        lab.tap.side_effect = extra_request
        with self.assertRaisesRegex(Failure, 'request sequence'):
            lab.exercise(self.server, self.full)

    def test_preview_and_cancel_detect_metadata_only_change(self):
        for index in (2, 3, 4):
            states = [self.before] * 5
            states[index] = (self.before[0], self.saved[1])
            self.snapshot.side_effect = states
            first, _, _ = lab.HTTPS['responses']()
            self.server.steps, self.server.agent = [first], 'Velum/0.2'
            with self.subTest(index=index), self.assertRaisesRegex(Failure, 'modified'):
                lab.exercise(self.server, self.full)

    def test_no_input_without_focus(self):
        lab.control.side_effect = lambda *lines: {'focused': 'false'}
        with self.assertRaisesRegex(Failure, 'focus'):
            lab.exercise(self.server, self.full)
        self.assertNotIn(call('input text Fixture/1.0'), self.shell.call_args_list)

    def test_summary_matches_one_merged_flutter_node(self):
        xml = ('<hierarchy><node package="app.velum" content-desc="Проверить ответ&#10;'
               'Ранее — 2 · Получено — 188&#10;К импорту — 188 · Дубликаты — 0&#10;'
               'С SNI — 188&#10;TCP — 94 · XHTTP — 94&#10;Формат — JSON Xray" '
               'enabled="true" bounds="[0,300][200,500]"/></hierarchy>')
        control = lab.X['control']
        with patch.dict(control.__globals__, shell=lambda _: xml.encode()):
            self.assertEqual(lab.LAB['control_center'](control(*lab.SUMMARY)), (100, 400))


if __name__ == '__main__':
    unittest.main()
