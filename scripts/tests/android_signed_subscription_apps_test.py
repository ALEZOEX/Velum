"""Offline-only checks for the signed two-subscription app scope lab."""
from argparse import Namespace
from contextlib import nullcontext
import json
from pathlib import Path
import runpy
from types import SimpleNamespace
import unittest
from unittest.mock import Mock, call, patch


lab = runpy.run_path(str(Path(__file__).resolve().parents[1] / 'test-android-signed-subscription-apps.py'))
GAME, CONTROL, INHERIT, DIRECT, ONLY = (lab[k] for k in ('GAME', 'CONTROL', 'INHERIT', 'DIRECT', 'ONLY'))
Failure = lab['LAB']['Failure']
UID = '10123'


class SignedSubscriptionApps(unittest.TestCase):
    def setUp(self):
        for target in ('subprocess.Popen', 'socket.socket'):
            self.enterContext(patch(target, side_effect=AssertionError('Offline only')))
        self.enterContext(patch('builtins.print'))
        self.e = e = Mock()
        self.server = SimpleNamespace(hits=[], nonce=b'original')
        self.enterContext(patch.dict(lab['run'].__globals__, shell=e.shell, tap=e.tap, ui=e.ui))
        self.enterContext(patch.dict(lab['MODES'], connected=e.connected, restart=e.restart,
                                     only_selected=e.only))
        self.enterContext(patch.dict(lab['APP'], session=e.initial, check_guest=e.check))
        self.enterContext(patch.dict(lab['LAB'], active=e.active))
        self.enterContext(patch.dict(lab['SCOPE'], boundary=e.boundary, exercise=e.exercise,
                                     control=e.control, find_probe=e.find))
        self.server_control = lab['SUB']['control']
        self.enterContext(patch.dict(lab['SUB'], pick_file=e.pick, control=e.subcontrol))
        self.enterContext(patch.dict(lab['SIGNED_VPN'].UPGRADE, guard=e.guard))
        self.enterContext(patch.object(lab['SCOPE']['probe'], 'check', e.probe))
        self.enterContext(patch.object(lab['vpn'], 'http', e.http))
        e.http.side_effect = lambda ip, nonce: self.server.hits.append(ip)
        e.probe.side_effect = self.probe
        e.shell.return_value = b''
        e.reveal.return_value = {'content-desc': lab['APPS'] + '\nОбход · общий выбор приложений Android'}
        self.enterContext(patch.dict(lab['run'].__globals__, reveal=e.reveal))
        e.boundary.return_value = set()
        e.connected.return_value = nullcontext()
        e.initial.return_value = nullcontext()

    def probe(self, nonce, verdict, *, expected_uid):
        self.assertEqual((nonce.encode(), verdict, expected_uid), (self.server.nonce, 'allow', UID))
        self.server.hits.extend(lab['SCOPE']['BOTH'])
        return (30221, 30222)

    def test_backup_cannot_prescribe_app_selection_or_consent(self):
        data = json.loads(lab['backup']())
        self.assertEqual((data['version'], data['format']), (2, 'velum-backup'))
        self.assertEqual(data['settings'], {'dns': '192.0.2.53'})
        self.assertEqual([row['uri'] for row in data['profiles']],
                         [f'socks5://10.0.2.2:19080#{name}' for name in (GAME, CONTROL)])
        self.assertEqual({row['subscriptionId'] for row in data['profiles']}, {'games', 'control'})
        for sub, profile in zip(data['subscriptions'], data['profiles'], strict=True):
            self.assertEqual(sub['id'], profile['subscriptionId'])
            self.assertEqual(sub['url'], 'https://' + sub['id'] + '.invalid/lab')
            self.assertIs(sub['autoUpdate'], False)
            self.assertNotIn('approvedRouting', sub)
            self.assertNotIn('androidAppScope', sub)
            self.assertEqual(sub['suggestedRouting'], dict(name='Xray', routeMode='rules', rules=[
                dict(type='protocol', value=t, action='proxy') for t in ('tcp', 'udp')
            ]))

    def test_reject_older_preview_before_guest_access(self):
        with self.assertRaisesRegex(Failure, 'preview.10'):
            lab['run'](Namespace(disposable=True, preview=9))
        self.e.shell.assert_not_called()

    def test_picker_failure_removes_only_the_generated_backup(self):
        self.e.pick.side_effect = Failure('cancelled')
        with patch.dict(lab['run'].__globals__, reveal=self.e.reveal):
            with self.assertRaisesRegex(Failure, 'cancelled'):
                lab['restore_fixture']()
        name, = self.e.pick.call_args.args
        self.assertRegex(name, r'^vl-[a-f0-9]{12}\.json$')
        path = '/sdcard/Download/' + name
        self.e.shell.assert_any_call(f'cat >> {path}', data=lab['backup']())
        self.e.shell.assert_called_with(f'rm -f {path} && test ! -e {path}')
        self.assertEqual(self.e.guard.call_args_list, [call(installed=True)] * 2)

    def test_summary_waits_for_the_measurement_below_the_fold(self):
        viewport = {'scrollable': 'true', 'bounds': '[0,100][600,1100]'}
        clipped = {'content-desc': lab['APPS'], 'bounds': '[0,1080][600,1100]'}
        row = {'content-desc': lab['APPS'] + '\nНапрямую · вне VPN 1',
               'bounds': '[0,580][600,720]'}
        frames = [[viewport, clipped], [viewport, row]]
        with patch.dict(lab['run'].__globals__, reveal=lab['reveal']), \
                patch.dict(lab['SUB'], app_screens=lambda: frames):
            self.assertIs(lab['check_summary'](DIRECT), row)
            self.e.shell.assert_called_once_with('input swipe 300 850 300 350 450')
            with self.assertRaisesRegex(Failure, 'Unexpected saved subscription mode'):
                lab['check_summary'](ONLY)

    def test_choose_distinguishes_search_text_from_server(self):
        field = {'class': 'android.widget.EditText', 'text': CONTROL}
        row = {'content-desc': f'{CONTROL}\nSOCKS5\n10.0.2.2'}
        control = self.server_control
        with patch.dict(control.__globals__, app_screens=lambda: [[field, row]]):
            with patch.dict(lab['SUB'], control=control):
                lab['choose'](GAME, CONTROL)
        self.assertEqual(self.e.tap.call_args_list[-2:], [call(field), call(row)])
        self.e.ui.assert_called_with(CONTROL, 'Подключить VPN', unique=True)

    def test_home_routes_checks_selected_subscription_before_approval(self):
        for name, title in ((GAME, 'games'), (CONTROL, 'control')):
            with self.subTest(name=name):
                self.e.reset_mock()
                self.e.ui.side_effect = lambda target, *args, **kwargs: target
                self.e.reveal.return_value = {'enabled': 'true'}
                lab['approve'](name, home_routes=True)
                self.e.assert_has_calls([
                    call.ui('Маршруты', name, 'Подключить VPN', unique=True),
                    call.tap('Маршруты'),
                    call.reveal(lab['RULES']),
                    call.tap(self.e.reveal.return_value),
                    call.ui('Закрыть', lab['RULES'], title, unique=True),
                    call.reveal('Принять правила'),
                ])
                self.e.shell.assert_called_once_with('input keyevent BACK')

    def test_wrong_home_provider_stops_before_app_selection(self):
        def screen(target, *labels, **kwargs):
            if target == 'Закрыть' and 'games' in labels:
                raise Failure('wrong provider')
            return target

        self.e.ui.side_effect = screen
        with self.assertRaisesRegex(Failure, 'wrong provider'):
            lab['save'](INHERIT, DIRECT, UID, home_routes=True)
        self.e.reveal.assert_called_once_with(lab['RULES'])
        self.e.control.assert_not_called()
        self.e.restart.assert_not_called()

    def test_back_from_reopened_picker_returns_to_review(self):
        self.e.ui.side_effect = lambda name, *args, **kwargs: name
        with patch.dict(lab['run'].__globals__, picker=self.e.picker):
            lab['save'](DIRECT, INHERIT, UID)
        actions = [c for c in self.e.mock_calls if c[0] in ('shell', 'tap')]
        self.assertEqual(actions[-3:], [call.shell('input keyevent BACK'),
                                        call.tap('Закрыть'), call.tap('VPN')])

    def test_double_check_after_restart(self):
        self.e.find.side_effect = [{'checked': 'false'}, {'checked': 'false'}]
        with patch.dict(lab['run'].__globals__, picker=self.e.picker):
            with self.assertRaisesRegex(Failure, 'lost after restart'):
                lab['save'](INHERIT, DIRECT, UID)
        self.e.ui.assert_any_call('Согласен, применить', 'Применить режим «Напрямую»?', unique=True)
        self.e.restart.assert_called_once_with(UID)
        self.assertEqual(self.e.picker.call_args_list, [call(INHERIT, home_routes=False), call(DIRECT, home_routes=False)])

    def test_control_cold_start_checks_saved_source_before_connection(self):
        with patch.dict(lab['run'].__globals__, choose=self.e.choose):
            lab['verify_control'](self.server, None, UID)
        self.e.assert_has_calls([
            call.shell('am force-stop app.velum'),
            call.shell('pidof app.velum || true'),
            call.shell(lab['MODES']['START'], timeout=45),
            call.ui(CONTROL, 'Подключить VPN', unique=True, timeout=90),
        ])
        self.e.ui.assert_any_call('control', 'Выбрана одобренная вами версия', lab['RULES'], unique=True)
        self.e.reveal.assert_called_with(lab['APPS'], full_row=True)

    def test_control_rejects_leaked_selection_before_connecting(self):
        self.e.reveal.return_value = {'content-desc': lab['APPS'] + '\nНапрямую · вне VPN 1'}
        with patch.dict(lab['run'].__globals__, choose=self.e.choose):
            with self.assertRaisesRegex(Failure, 'Unexpected saved'):
                lab['verify_control'](self.server, None, UID)
        self.e.connected.assert_not_called()

    def test_reset_rejects_shell_bypass(self):
        self.e.boundary.side_effect = [set(), {(4, 30221)}]
        self.e.only.side_effect = lambda *args: self.server.hits.extend(lab['SCOPE']['BOTH'] * 2)
        with patch.dict(lab['run'].__globals__, choose=self.e.choose, save=self.e.save):
            with self.assertRaisesRegex(Failure, 'Direct SYN'):
                lab['exercise'](self.server, None, UID, True)
        self.e.connected.assert_called_with(UID, GAME)

    def test_control_rejects_direct_traffic(self):
        self.e.boundary.return_value = {(4, 30221)}
        with patch.dict(lab['run'].__globals__, choose=self.e.choose):
            with self.assertRaisesRegex(Failure, 'Direct SYN'):
                lab['verify_control'](self.server, None, UID)
        self.e.connected.assert_called_once_with(UID, CONTROL)
        self.e.active.assert_called_once_with(CONTROL)
        start, end = self.e.boundary.call_args.kwargs['controls']
        self.assertNotEqual(start, end)

    def test_control_cannot_pass_on_shell_replies_alone(self):
        self.e.probe.side_effect = None
        with patch.dict(lab['run'].__globals__, choose=self.e.choose):
            with self.assertRaisesRegex(Failure, 'Unexpected traffic'):
                lab['verify_control'](self.server, None, UID)

    def test_both_direct_delivery_checks_are_in_addition_to_the_negative_control(self):
        events = []
        both = lab['SCOPE']['BOTH']

        def verify(server, stream, uid, *, app_direct):
            events.append(('positive', app_direct))
            server.hits.extend(both * 2)

        def offline(server, stream, uid, strict):
            events.append(('offline', strict))
            server.hits.extend(both * 2)

        self.e.only.side_effect = offline
        with patch.dict(lab['MODES'], verify_delivery=verify), \
                patch.dict(lab['run'].__globals__, choose=self.e.choose, save=self.e.save):
            lab['exercise'](self.server, None, UID, True, transfer=True)
        self.assertEqual(events, [('positive', True), ('offline', True), ('positive', False)])

    def test_control_and_only_are_bracketed_by_approved_source_modes(self):
        def drive(server, stream, uid, *, session, require_ipv6_direct):
            self.assertTrue(require_ipv6_direct)
            for phase in ('initial', 'excluded', 'restored'):
                with session(phase, uid):
                    pass

        self.e.exercise.side_effect = drive
        self.e.only.side_effect = lambda *args: self.server.hits.extend(lab['SCOPE']['BOTH'] * 2)
        with patch.dict(lab['run'].__globals__, choose=self.e.choose, save=self.e.save):
            lab['exercise'](self.server, None, UID, True)
        self.assertEqual(self.e.choose.call_args_list, [call(GAME, CONTROL), call(CONTROL, GAME)])
        self.assertEqual(self.e.save.call_args_list, [
            call(INHERIT, DIRECT, UID, home_routes=False), call(DIRECT, INHERIT, UID, home_routes=False),
            call(INHERIT, DIRECT, UID, home_routes=False), call(DIRECT, ONLY, UID, home_routes=False), call(ONLY, INHERIT, UID, home_routes=False)])
        self.e.only.assert_called_once_with(self.server, None, UID, True)
        self.assertEqual(self.e.connected.call_args_list[-2:], [call(UID, CONTROL), call(UID, GAME)])
        self.assertEqual(self.e.active.call_args_list, [call(CONTROL), call(GAME)])
        events = [entry[0] for entry in self.e.mock_calls if entry[0] in ('choose', 'save', 'only')]
        self.assertEqual(events, ['save', 'save', 'save', 'choose', 'choose', 'save', 'only', 'save'])


if __name__ == '__main__':
    unittest.main()
