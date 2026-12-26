"""Offline regression checks for the manual Android shrink lab."""
import argparse
import gzip
import importlib.util
import json
from pathlib import Path
import runpy
from types import SimpleNamespace
import unittest
from unittest.mock import Mock, call, patch


spec = importlib.util.spec_from_file_location(
    'manual_lab', Path(__file__).resolve().parents[1] / 'test-android-subscription-manual.py')
lab = importlib.util.module_from_spec(spec)
spec.loader.exec_module(lab)
Failure = lab.LAB['Failure']
store = runpy.run_path(str(Path(__file__).with_name('android_subscription_schedule_test.py')))['store']


class ManualTests(unittest.TestCase):
    def setUp(self):
        self.enterContext(patch('subprocess.Popen', side_effect=AssertionError('Offline only')))
        self.enterContext(patch('socket.socket', side_effect=AssertionError('No real sockets')))
        self.enterContext(patch('builtins.print'))
        self.state = store()
        self.small, full, _ = lab.HTTPS['responses']()
        self.server = SimpleNamespace(steps=[full], agent='Velum/0.2', unexpected=False)
        self.requests = []
        self.shell = self.enterContext(patch.object(lab, 'shell', side_effect=self.command))
        for func in (lab.X['check_store'], lab.SCHEDULE['stop']):
            self.enterContext(patch.dict(func.__globals__, shell=self.shell))
        self.enterContext(patch.dict(lab.X, select_by_sni=self.select))
        self.enterContext(patch.dict(lab.HTTPS, import_url=self.request, home=Mock(),
                                     wait_subscription=Mock()))
        self.enterContext(patch.dict(lab.UPGRADE, guard=Mock(), launch=Mock()))
        self.enterContext(patch.object(lab, 'ui', return_value='Подписки'))
        self.enterContext(patch.object(lab, 'control', side_effect=self.control))
        self.enterContext(patch.object(lab, 'tap', side_effect=self.tap))

    def command(self, cmd, **kwargs):
        self.assertNotIn('data', kwargs)
        if cmd == 'run-as app.velum cat no_backup/profiles.json':
            return json.dumps(self.state).encode()
        self.assertIn(cmd, ('am start -W -n app.velum/.MainActivity', 'am force-stop app.velum',
                            'pidof app.velum || test $? -eq 1', 'input swipe 100 400 100 133 400'))
        return b''

    def request(self):
        request = Mock(server=self.server, path='/velum',
                       headers={'Host': '10.0.2.2:19443', 'User-Agent': 'Velum/0.2'})
        lab.HTTPS['Fixture'].do_GET(request)
        if request.send_error.called:
            return
        body, = request.wfile.write.call_args.args
        if call('Content-Encoding', 'gzip') in request.send_header.call_args_list:
            body = gzip.decompress(body)
        self.requests.append(len(json.loads(body)))

    def select(self, current, count):
        self.assertEqual((current, count), ('North001', 188))
        self.state['selected'] = 187

    def control(self, *lines):
        if lines == lab.SCHEDULE['SUMMARY']:
            return {'enabled': 'true', 'bounds': '[0,300][200,500]'}
        return lines[0]

    def tap(self, target):
        if target in ('Обновить', 'Проверить'):
            self.request()
        sub = self.state['subscriptions'][0]
        if target == 'Обновить':
            sub.update(error=lab.ERROR, declinedReply=dict(received=2, imported=2, format='xray'))
        if target == 'Заменить список':
            self.state['profiles'] = self.state['profiles'][:2]
            self.state['selected'] = 0
            del sub['declinedReply']
            sub.update(error='', lastUpdated='2026-02-01T00:00:00.000Z',
                       importSummary='Импортировано 2 из 2. Пропущено дублей 0.')

    def exercise(self):
        lab.exercise(self.server, self.small)

    def test_manual_warning_cancel_restart_and_approve(self):
        self.exercise()
        self.assertEqual(self.requests, [188, 2, 2, 2])
        self.assertEqual(lab.HTTPS['wait_subscription'].call_args_list, [
            call(188), call(188, notice=lab.SCHEDULE['NOTICE']), call(188),
            call(188), call(188), call(2)])
        self.assertEqual([c.args[0] for c in lab.tap.call_args_list if c.args[0] != 'Подписки'],
                         ['Обновить', 'Проверить ответ подписки', 'Проверить', 'Отмена',
                          'Проверить ответ подписки', 'Проверить', 'Сохранить', 'Вернуться',
                          'Сохранить', 'Заменить список'])
        self.assertEqual(lab.control.call_args_list.count(call(*lab.SCHEDULE['SUMMARY'])), 2)
        details = call('Отклонённый ответ · JSON Xray', 'Распознано 2 · Дубликаты 0 · К импорту 2')
        self.assertEqual(lab.control.call_args_list.count(details), 4)
        warning = call('После сохранения серверов станет меньше — 2 вместо 188.')
        self.assertEqual(lab.control.call_args_list.count(warning), 3)
        for label in ('Заменить список серверов?', 'Было 188, останется 2.'):
            self.assertEqual(lab.control.call_args_list.count(call(label)), 2)
        self.assertEqual(lab.UPGRADE['launch'].call_args_list, [call('South188'), call('North001')])
        self.assertEqual(lab.UPGRADE['guard'].call_args_list, [call(installed=True)] * 3)

    def test_approval_must_clear_declined_reply(self):
        def stale(target):
            self.tap(target)
            if target == 'Заменить список':
                self.state['subscriptions'][0]['declinedReply'] = dict(
                    received=2, imported=2, format='xray')

        lab.tap.side_effect = stale
        with self.assertRaisesRegex(Failure, 'retained declined reply'):
            self.exercise()

    def test_disposable_and_isolation_required_before_install(self):
        with self.assertRaisesRegex(Failure, 'disposable'):
            lab.run(argparse.Namespace(disposable=False))
        with patch.dict(lab.LAB, isolation=Mock(side_effect=Failure('not isolated'))):
            with self.assertRaisesRegex(Failure, 'not isolated'):
                lab.run(argparse.Namespace(disposable=True))
        self.shell.assert_not_called()

    def test_no_timer(self):
        self.state['subscriptions'][0]['autoUpdate'] = True
        with self.assertRaisesRegex(Failure, 'automatic refresh'):
            self.exercise()
        self.assertEqual(self.requests, [188])

    def test_reject_partial_update_before_approval(self):
        for action in ('Обновить', 'Проверить', 'Отмена', 'Сохранить', 'Вернуться'):
            def change(target):
                self.tap(target)
                if target == action:
                    self.state['subscriptions'][0]['lastUpdated'] = 'changed'

            self.state = store()
            self.server.steps = [lab.HTTPS['responses']()[1]]
            lab.tap.side_effect = change
            with self.subTest(action=action), self.assertRaisesRegex(Failure, 'modified|changed'):
                self.exercise()

    def test_reject_lost_selection_after_restart(self):
        lab.UPGRADE['launch'].side_effect = lambda _: self.state.update(selected=0)
        with self.assertRaisesRegex(Failure, 'count or selection'):
            self.exercise()

    def test_reject_stale_preview(self):
        lab.tap.side_effect = lambda target: None if target == 'Проверить' else self.tap(target)
        with self.assertRaisesRegex(Failure, 'request sequence'):
            self.exercise()

    def test_reject_refetch_on_approval(self):
        def extra(target):
            self.tap(target)
            if target == action:
                self.request()

        for action in ('Сохранить', 'Вернуться', 'Заменить список'):
            self.state = store()
            self.server.steps = [lab.HTTPS['responses']()[1]]
            self.server.unexpected = False
            lab.tap.side_effect = extra
            with self.subTest(action=action), self.assertRaisesRegex(Failure, 'request sequence'):
                self.exercise()

    def test_reject_changed_identity_on_approval(self):
        def replace(target):
            self.tap(target)
            if target == 'Заменить список':
                self.state['profiles'][0]['id'] = 'new'

        lab.tap.side_effect = replace
        with self.assertRaisesRegex(Failure, 'identities'):
            self.exercise()


if __name__ == '__main__':
    unittest.main()
