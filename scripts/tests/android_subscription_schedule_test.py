"""Offline checks for the Android shrinking automatic refresh lab."""
import argparse
from copy import deepcopy
import gzip
import importlib.util
import json
from pathlib import Path
from types import SimpleNamespace
import unittest
from unittest.mock import Mock, call, patch


spec = importlib.util.spec_from_file_location(
    'schedule_lab', Path(__file__).resolve().parents[1] / 'test-android-subscription-schedule.py')
lab = importlib.util.module_from_spec(spec)
spec.loader.exec_module(lab)
Failure = lab.LAB['Failure']


def store():
    rows = []
    for i in range(1, 189):
        kind = 'tcp&security=reality' if i % 2 else 'xhttp&security=tls'
        rows.append(dict(id=str(i), subscriptionId='fixture',
                         name=('North' if i % 2 else 'South') + f'{i:03}',
                         uri=f'vless://192.0.2.1:443?type={kind}&sni=front{i}.invalid'))
    sub = dict(id='fixture', url=lab.HTTPS['URL'], title='VelumLab', autoUpdate=False,
               intervalMinutes=360, lastUpdated='2026-01-01T00:00:00.000Z',
               error='', userAgent='Velum/0.2', importFormat='xray',
               importSummary='Импортировано 188 из 188. Пропущено дублей 0.')
    return dict(version=2, selected=0, profiles=rows, subscriptions=[sub], settings={'test': True})


class ScheduleTests(unittest.TestCase):
    def setUp(self):
        self.enterContext(patch('subprocess.Popen', side_effect=AssertionError('Offline only')))
        self.enterContext(patch('socket.socket', side_effect=AssertionError('No real sockets')))
        self.enterContext(patch('builtins.print'))
        self.state = store()
        self.small, full, _ = lab.HTTPS['responses']()
        self.server = SimpleNamespace(steps=[full], agent='Velum/0.2', unexpected=False)
        self.requests = []
        self.writes = []
        self.shell = self.enterContext(patch.object(lab, 'shell', side_effect=self.command))
        self.enterContext(patch.dict(lab.X['check_store'].__globals__, shell=self.shell))
        self.enterContext(patch.dict(lab.X, select_by_sni=self.select))
        self.enterContext(patch.dict(lab.HTTPS, import_url=self.request,
                                     hide_keyboard=Mock(), home=Mock(), wait_subscription=Mock()))
        self.enterContext(patch.dict(lab.UPGRADE, guard=Mock(), launch=Mock()))
        self.enterContext(patch.object(lab, 'ui', return_value='Подписки'))
        self.enterContext(patch.object(lab, 'tap', side_effect=self.tap))
        self.enterContext(patch.object(lab, 'control', side_effect=self.control))
        self.enterContext(patch.object(lab.time, 'sleep', side_effect=self.tick))

    def command(self, cmd, **kwargs):
        if cmd == 'run-as app.velum cat no_backup/profiles.json':
            return json.dumps(self.state).encode()
        if 'data' in kwargs:
            self.assertTrue(cmd.startswith('run-as app.velum sh '))
            self.assertIn('mv profiles.schedule profiles.json', cmd)
            self.writes.append(json.loads(kwargs['data']))
            self.state = deepcopy(self.writes[-1])
        return b''

    def request(self, agent='Velum/0.2'):
        request = Mock(server=self.server, path='/velum',
                       headers={'Host': '10.0.2.2:19443', 'User-Agent': agent})
        lab.HTTPS['Fixture'].do_GET(request)
        if request.send_error.called:
            return
        body, = request.wfile.write.call_args.args
        if call('Content-Encoding', 'gzip') in request.send_header.call_args_list:
            body = gzip.decompress(body)
        self.requests.append((agent, len(json.loads(body))))

    def select(self, current, count):
        self.assertEqual((current, count), ('North001', 188))
        self.state['selected'] = 187

    def tick(self, seconds):
        if self.server.steps:
            self.request()
        else:
            # Commit on a separate poll after the response.
            self.state['subscriptions'][0].update(
                error=lab.ERROR, declinedReply=dict(received=2, imported=2, format='xray'))

    def control(self, *lines):
        if not lines:
            return {'focused': 'true'}
        if len(lines) == 5:
            return {'enabled': 'true', 'bounds': '[0,300][200,500]'}
        return lines[0]

    def tap(self, target):
        if target == 'Проверить':
            self.request('Fixture/1.0')

    def test_schedule_restart_review_and_cancel(self):
        lab.exercise(self.server, self.small)
        self.assertEqual(self.requests, [('Velum/0.2', 188), ('Velum/0.2', 2), ('Fixture/1.0', 2)])
        expected = store()
        expected['selected'] = 187
        expected['subscriptions'][0].update(autoUpdate=True, intervalMinutes=15,
                                            lastUpdated='2020-01-01T00:00:00.000Z')
        self.assertEqual(self.writes, [expected])
        expected['subscriptions'][0].update(
            error=lab.ERROR, declinedReply=dict(received=2, imported=2, format='xray'))
        self.assertEqual(self.state, expected)
        self.assertEqual(lab.UPGRADE['launch'].call_args_list, [call('South188')] * 2)
        self.assertEqual(lab.UPGRADE['guard'].call_args_list, [call(installed=True)] * 3)
        lab.control.assert_any_call(lab.NOTICE)
        details = call('Отклонённый ответ · JSON Xray', 'Распознано 2 · Дубликаты 0 · К импорту 2')
        self.assertEqual(lab.control.call_args_list.count(details), 2)
        lab.HTTPS['wait_subscription'].assert_called_once_with(188)
        lab.control.assert_any_call(*lab.SUMMARY)
        lab.control.assert_any_call('После сохранения серверов станет меньше — 2 вместо 188.')
        lab.tap.assert_any_call('Отмена')
        self.assertNotIn(call('Обновить'), lab.tap.call_args_list)

    def test_reject_invalid_declined_reply(self):
        sub = self.state['subscriptions'][0]
        sub['error'] = lab.ERROR
        for reply in (None, dict(received=2.0, imported=2, format='xray'),
                      dict(received=2, imported=2.0, format='xray'),
                      dict(received=2, imported=1, format='xray'),
                      dict(received=2, imported=2, format='links'),
                      dict(received=2, imported=2, format='xray', extra=True)):
            sub['declinedReply'] = reply
            with self.subTest(reply=reply), self.assertRaisesRegex(Failure, 'declined reply'):
                lab.snapshot(0, 188, lab.ERROR)

    def test_opt_in_and_isolation_required(self):
        with self.assertRaisesRegex(Failure, 'disposable'):
            lab.run(argparse.Namespace(disposable=False))
        with patch.dict(lab.LAB, isolation=Mock(side_effect=Failure('not isolated'))):
            with self.assertRaisesRegex(Failure, 'not isolated'):
                lab.run(argparse.Namespace(disposable=True))
        self.shell.assert_not_called()

    def test_no_write_when_guard_or_stop_fails(self):
        lab.UPGRADE['guard'].side_effect = Failure('wrong lab')
        with self.assertRaisesRegex(Failure, 'wrong lab'):
            lab.schedule(None)
        self.shell.assert_not_called()
        lab.UPGRADE['guard'].side_effect = None
        self.shell.side_effect = [b'', b'123']
        with self.assertRaisesRegex(Failure, 'still running'):
            lab.schedule(None)
        self.assertFalse(self.writes)

    def test_reject_changed_provider_or_additional_subscription(self):
        imported = lab.snapshot(0, 188)
        self.state['selected'] = 187
        self.state['subscriptions'][0]['url'] = 'https://other.invalid/'
        with self.assertRaisesRegex(Failure, 'unexpected fixture'):
            lab.schedule(imported)
        self.state['subscriptions'] = [imported[1], imported[1]]
        with self.assertRaisesRegex(Failure, 'unexpected fixture'):
            lab.schedule(imported)
        self.assertFalse(self.writes)

    def test_missing_timer_request_times_out(self):
        with patch.object(lab.time, 'monotonic', side_effect=[0, 101]):
            with self.assertRaisesRegex(Failure, 'timeout'):
                lab.exercise(self.server, self.small)

    def test_reject_false_success_timestamp_after_timer(self):
        def changed(seconds):
            self.tick(seconds)
            self.state['subscriptions'][0]['lastUpdated'] = '2026-02-01T00:00:00.000Z'

        lab.time.sleep.side_effect = changed
        with self.assertRaisesRegex(Failure, 'changed saved data'):
            lab.exercise(self.server, self.small)

    def test_reject_lost_sni_after_restart(self):
        def launch(name):
            if lab.UPGRADE['launch'].call_count == 2:
                self.state['profiles'][-1]['uri'] += 'x'

        lab.UPGRADE['launch'].side_effect = launch
        with self.assertRaisesRegex(Failure, 'profile 188'):
            lab.exercise(self.server, self.small)

    def test_auto_retry_cannot_satisfy_review(self):
        lab.tap.side_effect = lambda target: self.request() if target == 'Проверить' else None
        with self.assertRaisesRegex(Failure, 'request sequence'):
            lab.exercise(self.server, self.small)

    def test_cancellation_cannot_clear_persisted_error(self):
        def clear(target):
            self.tap(target)
            if target == 'Отмена':
                self.state['subscriptions'][0]['error'] = ''

        lab.tap.side_effect = clear
        with self.assertRaisesRegex(Failure, 'subscription status'):
            lab.exercise(self.server, self.small)

    def test_extra_request_on_cancel_fails(self):
        def extra(target):
            self.tap(target)
            if target == 'Отмена':
                self.request('Fixture/1.0')

        lab.tap.side_effect = extra
        with self.assertRaisesRegex(Failure, 'request sequence'):
            lab.exercise(self.server, self.small)


if __name__ == '__main__':
    unittest.main()
