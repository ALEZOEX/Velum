"""Offline checks for named provider Auto on a signed Android release."""
from contextlib import nullcontext
import hashlib
import importlib.util
import json
from pathlib import Path
import unittest
from unittest.mock import MagicMock, Mock, call, patch


spec = importlib.util.spec_from_file_location(
    'signed_auto', Path(__file__).resolve().parents[1] / 'test-android-signed-auto.py')
lab = importlib.util.module_from_spec(spec)
spec.loader.exec_module(lab)
Failure = lab.LAB['Failure']
REVEAL = lab.APPS['reveal']
RESULT = 'Выбран лучший · TCP · <1 мс'
FAILED = 'Последний замер TCP · нет соединения'


def screen(name, message=''):
    return [{'content-desc': f'{name}\nSOCKS5\n10.0.2.2'},
            {'content-desc': 'Название | Авто\nРазовый выбор в группе Auto провайдера',
             'enabled': 'true', 'clickable': 'true'},
            {'text': 'Подключить VPN'}, {'text': 'VPN выключен'}, {'text': message}]


class SignedAutoTest(unittest.TestCase):
    def setUp(self):
        for target in ('subprocess.Popen', 'socket.socket'):
            self.enterContext(patch(target, side_effect=AssertionError('Offline only')))
        self.enterContext(patch('builtins.print'))
        self.args = lab.parser().parse_args(['--disposable', '--previous', 'old.apk', '--apk', 'new.apk',
                                             '--preview', '10', '--official'])
        self.e = e = Mock()
        self.server = server = Mock()
        self.outside = Mock()
        self.connection = MagicMock()
        self.connection.recv.return_value = b''
        server.get_request.return_value = self.connection, ('127.0.0.1', 50000)
        e.listener.return_value = nullcontext(self.outside)
        e.peer.return_value = nullcontext(server)
        e.candidate.return_value = self.args.apk, 19009
        e.shell.return_value = b''
        e.ui.side_effect = lambda name, *args, **kwargs: name
        e.reveal.side_effect = lambda label, **kwargs: label
        e.select.side_effect = lambda readers, w, x, timeout: ([server] if timeout else [], [], [])
        e.screens.side_effect = [[screen(lab.OUTSIDE)],
                                 [screen(lab.WINNER, RESULT)],
                                 [[{'text': '№2 · VelumClosed', 'bounds': '[0,10][100,50]'},
                                   {'text': FAILED, 'bounds': '[110,20][150,40]', 'enabled': 'true'}]],
                                 [screen(lab.WINNER)]]
        e.connection.side_effect = [(('123', 'tun0'), (1, 2)), (('123', 'tun0'), (2, 3))]
        e.http.side_effect = lambda ip, nonce: server.hits.append(ip)
        e.tunnels.return_value = []
        e.uplinks.return_value = {}
        self.enterContext(patch.dict(vars(lab), shell=e.shell, tap=e.tap, ui=e.ui))
        self.enterContext(patch.dict(lab.APPS, reveal=e.reveal))
        self.enterContext(patch.dict(lab.APPS['restore_fixture'].__globals__,
                                     reveal=e.reveal, shell=e.shell, tap=e.tap, ui=e.ui))
        self.enterContext(patch.dict(lab.SUB, pick_file=e.pick, app_screens=e.screens))
        self.enterContext(patch.dict(lab.PREP, guard=e.guard, system_ui=e.system, confirm=e.confirm))
        e.warm.return_value = nullcontext()
        e.greeting.return_value = b'\x05\x00\nNC=0'
        self.enterContext(patch.dict(lab.PREP, prepare_uplinks=e.prepare))
        self.enterContext(patch.dict(lab.PREP['LOCK'], direct_tcp=e.greeting))
        self.enterContext(patch.dict(lab.VPN.PEER, route_peer=e.warm))
        self.enterContext(patch.dict(lab.SIGNED, candidate=e.candidate))
        self.enterContext(patch.dict(lab.UPGRADE, guard=e.installed, install=e.install, launch=e.launch))
        self.enterContext(patch.dict(lab.LAB, tunnels=e.tunnels, uplinks=e.uplinks, active=e.active,
                                     http=e.http, expect_tunnels=e.disconnected))
        self.enterContext(patch.dict(lab.ROUTES, connection=e.connection))
        self.enterContext(patch.object(lab.select, 'select', e.select))
        self.enterContext(patch.object(lab.threading, 'Thread', e.thread))
        self.enterContext(patch.object(lab.socket, 'create_server', e.listener))
        self.enterContext(patch.object(lab.peer, 'Server', e.peer))
        self.enterContext(patch.object(lab.peer, 'isolated', return_value=True))

    def test_backup_carries_exact_membership_separate_from_subscription_title(self):
        data = json.loads(lab.backup())
        self.assertEqual((data['format'], data['version'], data['selected']), ('velum-backup', 2, 0))
        self.assertEqual(data['settings'], {'dns': '192.0.2.53'})
        source, = data['subscriptions']
        self.assertIs(source['autoUpdate'], False)
        self.assertEqual(source['url'], 'https://lab.invalid/feed')
        self.assertEqual(source['autoTitle'], 'Название | Авто')
        self.assertNotEqual(source['autoTitle'], source['title'] + ' | Авто')
        links = ['socks5://10.0.2.2:19081#VelumOutside', 'socks5://127.0.0.1:19080#VelumClosed',
                 'socks5://10.0.2.2:19080#VelumLab']
        self.assertEqual(data['profiles'], [dict(subscriptionId=source['id'], uri=link) for link in links])
        self.assertEqual(source['autoTransports'],
                         [hashlib.sha256(link.split('#')[0].encode()).hexdigest() for link in links[1:]])

    def test_only_disposable_official_registered_previews_before_any_access(self):
        unknown = max(lab.SIGNED['SIGNED']['PAIRS']) + 1
        for key, value in [('disposable', False), ('official', False), ('preview', 9), ('preview', unknown)]:
            with patch.object(self.args, key, value), self.assertRaises(Failure):
                lab.run(self.args)
        self.e.guard.assert_not_called()
        self.e.candidate.assert_not_called()
        self.e.listener.assert_not_called()

    def test_newest_preview_still_checks_signer_before_binding_or_installing(self):
        latest = max(lab.SIGNED['SIGNED']['PAIRS'])
        self.assertGreaterEqual(latest, 11)
        args = lab.parser().parse_args(['--disposable', '--previous', 'old.apk', '--apk', 'new.apk',
                                        '--preview', str(latest), '--official'])
        self.e.candidate.side_effect = Failure('signer')
        with self.assertRaisesRegex(Failure, 'signer'):
            lab.run(args)
        self.e.guard.assert_called_once_with(disposable_local=True)
        self.e.candidate.assert_called_once_with(args)
        self.e.listener.assert_not_called()
        self.e.install.assert_not_called()

    def test_hosted_guard_signer_and_isolation_precede_bind_and_install(self):
        self.args.hosted = True
        e = self.e
        e.guard.side_effect = Failure('guest')
        with self.assertRaisesRegex(Failure, 'guest'):
            lab.run(self.args)
        e.guard.assert_called_once_with(disposable_local=False)
        e.candidate.assert_not_called()
        e.guard.side_effect = None
        e.candidate.side_effect = Failure('signature')
        with self.assertRaisesRegex(Failure, 'signature'):
            lab.run(self.args)
        e.candidate.side_effect = None
        with patch.object(lab.peer, 'isolated', return_value=False), self.assertRaises(Failure):
            lab.run(self.args)
        e.listener.assert_not_called()
        e.peer.assert_not_called()
        e.install.assert_not_called()

    def test_empty_guest_must_receive_a_greeting_before_install(self):
        for result in (b'', b'\x05\x00\nNC=1', b'nc: connect: No route to host\nNC=1', b'\nNC=0'):
            self.e.greeting.return_value = result
            with self.subTest(result=result), self.assertRaisesRegex(Failure, 'guest SOCKS greeting'):
                lab.run(self.args)
        self.e.install.assert_not_called()
        self.e.listener.assert_not_called()
        self.e.peer.assert_not_called()

    def test_hosted_preflight_cannot_change_or_skip_guest_guard(self):
        self.args.hosted = True
        self.e.prepare.side_effect = Failure('no path')
        with self.assertRaisesRegex(Failure, 'no path'):
            lab.run(self.args)
        self.e.prepare.assert_called_once_with(disposable_local=False)
        self.e.guard.assert_called_once_with(disposable_local=False)
        self.e.install.assert_not_called()

    def test_real_row_and_tcp_taps_restart_then_traffic(self):
        lab.run(self.args)
        e = self.e
        e.guard.assert_called_once_with(disposable_local=True)
        e.candidate.assert_called_once_with(self.args)
        e.prepare.assert_called_once_with(disposable_local=True)
        e.greeting.assert_called_once_with()
        actions = [item[0] for item in e.mock_calls
                   if item[0] in ('guard', 'candidate', 'warm', 'prepare', 'greeting', 'listener', 'install')]
        self.assertEqual(actions, ['guard', 'candidate', 'warm', 'prepare', 'greeting', 'listener', 'install'])
        e.listener.assert_called_once_with(('127.0.0.1', 19081))
        e.peer.assert_called_once_with(('127.0.0.1', 19080), lab.APPS['SCOPE']['Observer'])
        e.install.assert_called_once_with(self.args.apk, 19009, replace=False)
        e.ui.assert_any_call(lab.OUTSIDE, lab.POWER, timeout=60)
        self.assertEqual(e.tap.call_args_list[-4:], [call(screen(lab.OUTSIDE)[1]), call('Только TCP'),
                                                    call('Подключить VPN'), call('Отключить VPN')])
        e.ui.assert_any_call('Только TCP', 'Серверов в группе Auto провайдера · 2',
                             'Выберем сервер без запуска VPN.', 'Проверить через серверы', unique=True)
        self.connection.recv.assert_called_once_with(1)
        self.assertEqual([c for c in e.mock_calls if c[0] in ('launch', 'active', 'http', 'disconnected')],
                         [call.launch('VelumLab'), call.active('VelumLab'),
                          call.http('198.51.100.10', self.server.nonce), call.disconnected(0)])
        self.assertEqual([c.args[1] for c in e.confirm.call_args_list], ['OK', 'Allow'])
        self.server.shutdown.assert_called_once()
        e.thread.return_value.join.assert_called_once()

    def test_restore_failure_cleans_only_generated_file(self):
        self.e.pick.side_effect = Failure('cancelled')
        with self.assertRaisesRegex(Failure, 'cancelled'):
            lab.restore()
        name, = self.e.pick.call_args.args
        self.assertRegex(name, r'^vl-[a-f0-9]{12}\.json$')
        path = '/sdcard/Download/' + name
        self.e.shell.assert_any_call(f'umask 077; set -C; : > {path}')
        self.e.shell.assert_any_call(f'cat >> {path}', data=lab.backup())
        self.e.shell.assert_called_with(f'rm -f {path} && test ! -e {path}')
        self.assertEqual(self.e.installed.call_args_list, [call(installed=True)] * 2)

    def test_title_transport_result_and_group_must_match_one_idle_frame(self):
        bad = screen(lab.WINNER, RESULT)
        bad[0] = {'text': lab.WINNER}
        bad.append({'text': 'SOCKS5\n10.0.2.2'})
        disabled = screen(lab.WINNER, RESULT)
        disabled[1]['clickable'] = 'false'
        for frame in [bad, disabled, screen('№3 · VelumLab', RESULT), screen(lab.WINNER, RESULT) * 2,
                      screen(lab.WINNER, RESULT) + [{'text': 'Отключить VPN'}],
                      screen(lab.WINNER, 'Выбран лучший · TCP · 0 мс'),
                      screen(lab.WINNER, 'Выбран лучший · TCP · 3001 мс'),
                      screen(lab.WINNER, 'Выбран по HTTPS · 4 мс')]:
            self.e.screens.side_effect = [[frame]]
            with self.assertRaises(Failure):
                lab.home(lab.WINNER, measured=True)
        self.e.screens.side_effect = [[screen(lab.WINNER, RESULT)]]
        with self.assertRaisesRegex(Failure, 'premature'):
            lab.home(lab.WINNER)

    def test_scroll_past_clipped_server_title_before_checking_measurement(self):
        # Android can expose the row's label while only 10 px are visible
        # and its separate TCP measurement has not entered the viewport.
        panel = {'scrollable': 'true', 'bounds': '[0,252][720,904]'}
        clipped = {'content-desc': '№2 · VelumClosed\nSOCKS5', 'bounds': '[24,894][696,904]'}
        shown = dict(clipped, bounds='[24,568][696,672]')
        speed = {'content-desc': FAILED, 'bounds': '[348,573][553,650]', 'enabled': 'true'}
        first = [[panel, clipped], [panel, shown, speed]]
        self.e.screens.side_effect = [iter(first), [[panel, shown, speed]]]
        with patch.dict(lab.APPS, reveal=REVEAL), patch.dict(REVEAL.__globals__, shell=self.e.shell):
            lab.failed_member()
        self.e.shell.assert_called_once_with('input swipe 360 741 360 415 450')

    def test_closed_member_must_have_a_failed_measurement(self):
        self.e.screens.side_effect = [[[{'text': '№2 · VelumClosed\nSOCKS5 · ' + FAILED}]],
                                      [[{'text': '№2 · VelumClosed', 'bounds': '[0,10][100,50]'},
                                        {'text': FAILED, 'bounds': '[110,60][150,90]', 'enabled': 'true'}]]]
        lab.failed_member()
        with self.assertRaisesRegex(Failure, 'closed'):
            lab.failed_member()

    def test_reject_early_outside_duplicate_missing_and_late_dials(self):
        for turn, sockets in [(0, [self.server]), (1, [self.outside]), (2, []),
                              (2, [self.server, self.outside]), (3, [self.server]),
                              (4, [self.outside]), (5, [self.outside])]:
            with self.subTest(turn=turn):
                ready = [[], [], [self.server], [], [], []]
                ready[turn] = sockets
                self.e.select.side_effect = [(s, [], []) for s in ready]
                with patch.object(lab, 'home'), patch.object(lab, 'failed_member'), self.assertRaises(Failure):
                    lab.run(self.args)

    def test_payload_or_vpn_during_auto_blocks_consent(self):
        for kind in ('payload', 'tun', 'network'):
            self.connection.recv.return_value = b'X' if kind == 'payload' else b''
            self.e.tunnels.side_effect = [[], ['tun0'] if kind == 'tun' else []]
            self.e.uplinks.side_effect = [{}, {'VPN': '123'} if kind == 'network' else {}]
            with patch.object(lab, 'home'), self.assertRaises(Failure):
                lab.run(self.args)
        self.e.confirm.assert_not_called()

    def test_restart_requires_process_exit_and_the_same_selection(self):
        for still_running in (True, False):
            self.e.shell.return_value = b'123' if still_running else b''
            self.e.screens.side_effect = [[screen(lab.OUTSIDE)], [screen(lab.WINNER, RESULT)],
                                          [screen(lab.OUTSIDE)]]
            with patch.object(lab, 'failed_member'), self.assertRaises(Failure):
                lab.run(self.args)
        self.e.launch.assert_called_once_with(lab.WINNER)
        self.e.confirm.assert_not_called()

    def test_http_alone_cannot_replace_the_socks_witness(self):
        self.e.http.side_effect = None
        with self.assertRaisesRegex(Failure, 'SOCKS5 destinations'):
            lab.run(self.args)
        self.e.disconnected.assert_called_once_with(0)

    def test_stalled_traffic_disconnects_without_a_success(self):
        self.e.connection.side_effect = [(('123', 'tun0'), (1, 2)), (('123', 'tun0'), (1, 3))]
        with self.assertRaisesRegex(Failure, 'TUN counters'):
            lab.run(self.args)
        self.e.disconnected.assert_called_once_with(0)
        self.server.shutdown.assert_called_once()


if __name__ == '__main__':
    unittest.main()
