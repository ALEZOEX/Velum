"""Offline checks for the signed Android VPN lab. No SDK, ADB or sockets."""
from argparse import Namespace
from collections import Counter
from contextlib import nullcontext
import importlib.util
from pathlib import Path
import unittest
from unittest.mock import Mock, call, patch


spec = importlib.util.spec_from_file_location(
    'signed_vpn', Path(__file__).resolve().parents[1] / 'test-android-signed-vpn.py')
lab = importlib.util.module_from_spec(spec)
spec.loader.exec_module(lab)
Failure = lab.LAB['Failure']


class SignedVpnTest(unittest.TestCase):
    def test_beta_button_can_use_the_official_adjacent_pair(self):
        argv = ['--disposable', '--previous', 'old.apk', '--apk', 'new.apk', '--ndk', 'ndk']
        ordinary = lab.vpn_parser().parse_args(argv)
        self.assertFalse(ordinary.official or ordinary.text_disconnect)
        args = lab.vpn_parser().parse_args(argv + ['--preview', '14', '--official', '--text-disconnect'])
        self.assertEqual(args.preview, 14)
        self.assertTrue(args.official)
        self.assertTrue(args.text_disconnect)
        self.e.candidate.side_effect = Failure('certificate mismatch')
        with self.assertRaisesRegex(Failure, 'certificate mismatch'):
            lab.run(args)
        self.e.candidate.assert_called_once_with(args)
        self.e.install.assert_not_called()

    def setUp(self):
        for target in ('subprocess.Popen', 'socket.socket'):
            self.enterContext(patch(target, side_effect=AssertionError('Offline only')))
        self.enterContext(patch('builtins.print'))
        self.args = Namespace(disposable=True, preview=True, previous=Path('old.apk'),
                              apk=Path('new.apk'), ndk=Path('ndk'))
        self.e = e = Mock()
        self.hits = Counter()
        self.enterContext(patch.dict(lab.PREP, guard=e.guard, system_ui=e.system, confirm=e.confirm))
        self.enterContext(patch.dict(lab.SIGNED, candidate=e.candidate))
        e.candidate.return_value = (self.args.apk, 19000)
        self.enterContext(patch.dict(lab.UPGRADE, install=e.install, guard=e.installed))
        self.enterContext(patch.dict(lab.PEER, route_peer=e.peer, TARGETS=lab.PEER['TARGETS'].copy()))
        e.peer.return_value = nullcontext(self.hits.copy)
        self.enterContext(patch.dict(lab.SUB, import_file=e.file, control=e.control))
        e.control.side_effect = [{'focused': 'true'}, {'text': '192.0.2.53'}, {}]
        self.enterContext(patch.dict(lab.LAB, isolation=e.isolation, emulator=e.emulator,
                                     expect_tunnels=e.tunnels, active=e.active, control_center=lambda _: (90, 600)))
        self.enterContext(patch.dict(vars(lab), ui=e.ui, tap=e.tap, shell=e.shell))
        e.ui.side_effect = lambda name, *args, **kwargs: {'text': name}
        self.enterContext(patch.dict(lab.ROUTES, connection=e.connection))
        e.connection.side_effect = [(('123', 'tun0'), (1, 2)), (('123', 'tun0'), (2, 3))]
        self.enterContext(patch.dict(lab.ROUTES['traffic'].__globals__, exchange=self.exchange))
        self.enterContext(patch('subprocess.run', side_effect=self.compile))

    def compile(self, command, **kwargs):
        self.assertEqual(kwargs['input'], lab.ROUTES['SOURCE'].encode())
        command[-1].write_bytes(b'inert')

    def exchange(self, protocol, host, port, data):
        if port == 53:
            self.assertEqual((protocol, host), ('UDP', '172.28.0.2'))
            key, data = lab.PEER['dns_reply'](data)
        else:
            self.assertIn(host, lab.PEER['TARGETS'])
            key = protocol, host, port
        self.hits[key] += 1
        return b'DATA\n' + data

    def test_requires_fresh_lab_then_signed_candidate_before_peer_or_install(self):
        self.args.disposable = False
        with self.assertRaises(Failure):
            lab.run(self.args)
        self.e.guard.assert_not_called()
        self.args.disposable = True
        self.e.guard.side_effect = Failure('not isolated')
        with self.assertRaisesRegex(Failure, 'not isolated'):
            lab.run(self.args)
        self.e.candidate.assert_not_called()
        self.e.guard.side_effect = None
        self.e.candidate.side_effect = Failure('certificate mismatch')
        with self.assertRaisesRegex(Failure, 'certificate mismatch'):
            lab.run(self.args)
        self.e.peer.assert_not_called()
        self.e.install.assert_not_called()

    def test_signed_import_consent_traffic_and_disconnect(self):
        lab.run(self.args)
        e = self.e
        e.guard.assert_called_once_with(disposable_local=True)
        e.candidate.assert_called_once_with(self.args)
        e.install.assert_called_once_with(self.args.apk, 19000, replace=False)
        e.file.assert_called_once_with(data=b'socks5://10.0.2.2:19080#VelumLab', first='VelumLab',
                                       preview='Ссылки · новых профилей — 1 из 1')
        e.control.assert_called_with('Сервер DNS', '192.0.2.53')
        self.assertEqual([c.args[0] for c in e.system.call_args_list],
                         ['com.android.vpndialogs', 'com.android.permissioncontroller'])
        self.assertEqual([c.args[1] for c in e.confirm.call_args_list], ['OK', 'Allow'])
        for host in ('198.51.100.10', '2001:db8::10'):
            for protocol in ('TCP', 'UDP'):
                self.assertGreater(self.hits[protocol, host, 18080], 0)
        for kind in ('A', 'AAAA'):
            self.assertGreater(self.hits[kind, 'route.test'], 0)
        e.tap.assert_called_with({'text': 'Отключить VPN'})
        e.tunnels.assert_called_once_with(0)
        self.assertEqual(e.installed.call_args_list, [call(installed=True)] * 2)
        for invocation in e.shell.call_args_list:
            self.assertNotRegex(invocation.args[0], 'run-as|pm grant|appops|settings put')

    def test_text_disconnect_taps_only_button_and_rejects_lingering_tun(self):
        self.args.text_disconnect = True
        self.e.tunnels.side_effect = Failure('still active')
        wait = lab.LAB['wait_ui']
        dump = """<hierarchy>
            <node package="app.velum" content-desc="Отключить VPN" clickable="true"/>
            <node package="app.velum" content-desc="VelumLab"/>
            <node package="app.velum" content-desc="Отключить" clickable="true"/>
        </hierarchy>"""

        def lookup(name, *args, **kwargs):
            if name == 'Отключить':
                with patch.dict(wait.__globals__, shell=lambda _: dump):
                    return wait(name, *args, **kwargs)
            return {'text': name}

        self.e.ui.side_effect = lookup
        with self.assertRaisesRegex(Failure, 'still active'):
            lab.run(self.args)
        self.assertEqual(lab.LAB['label'](self.e.tap.call_args.args[0]),
                         'Отключить')
        self.e.ui.assert_called_with('VPN выключен', 'Подключить VPN')
        self.e.tunnels.assert_called_once_with(0)

    def test_missing_text_button_never_falls_back_to_orb(self):
        self.args.text_disconnect = True

        def lookup(name, *args, **kwargs):
            if name == 'Отключить':
                raise Failure('missing text button')
            return {'text': name}

        self.e.ui.side_effect = lookup
        with self.assertRaisesRegex(Failure, 'missing text button'):
            lab.run(self.args)
        self.e.ui.assert_called_with('Отключить', 'Отключить VPN', lab.NAME, unique=True)
        self.assertNotIn(call({'text': 'Отключить VPN'}), self.e.tap.call_args_list)

    def test_subscription_routing_pushes_apps_below_settings_viewport(self):
        self.check_settings_scroll('Подключение')

    def test_routing_section_above_fold(self):
        self.check_settings_scroll('Маршрутизация VPN')

    def check_settings_scroll(self, heading):
        def screen(*labels):
            return '<hierarchy>' + ''.join(
                f'<node package="app.velum" content-desc="{label}"/>' for label in labels
            ) + '</hierarchy>'

        # Exercise the actual wait_ui retry, including an intermediate home
        # frame where the subscription tile and VPN tab are also visible.
        home = screen('Настройки', 'VelumLab', 'Правила подписки', 'VPN', 'Серверы')
        top = screen('Настройки', heading, 'Правила подписки', 'VPN', 'Серверы')
        blocked = screen('Настройки', 'VelumLab', 'Импортировано 1 из 1. Пропущено дублей 0.')
        dumps = Mock(side_effect=[
            blocked, screen('VelumLab'), home, home, top, top, screen('VPN', 'Приложения VPN'),
            screen('Сервер DNS', 'VPN'), screen('Сервер DNS'),
            screen('Сохранить', 'Отмена'), screen('Сохранить'), screen('VPN'),
        ])
        wait = lab.LAB['wait_ui']
        clock = Mock()
        clock.monotonic.return_value = 0
        swipe_frames = []

        def capture(command):
            if command.startswith('input swipe'):
                swipe_frames.append(dumps.call_count)

        tap_frames = []
        self.e.tap.side_effect = lambda node: tap_frames.append(dumps.call_count)
        self.e.shell.side_effect = capture
        with patch.object(lab, 'ui', wait), patch.dict(wait.__globals__, shell=dumps, time=clock):
            lab.configure_dns()
        self.assertEqual(tap_frames[0], 3)
        self.assertEqual(swipe_frames, [5])
        self.e.shell.assert_any_call('input swipe 90 450 90 200 500')
        self.e.control.assert_called_with('Сервер DNS', '192.0.2.53')

    def test_unverified_dns_stops_before_consent(self):
        self.e.control.side_effect = [{'focused': 'true'}, {'text': 'other'}]
        with self.assertRaisesRegex(Failure, 'DNS input'):
            lab.run(self.args)
        self.e.system.assert_not_called()

    def test_missing_consent_cannot_reach_traffic(self):
        self.e.system.side_effect = Failure('no consent')
        with self.assertRaisesRegex(Failure, 'no consent'):
            lab.run(self.args)
        self.e.connection.assert_not_called()

    def test_echo_without_peer_counter_fails_and_disconnects(self):
        self.e.peer.return_value = nullcontext(Counter)
        with self.assertRaisesRegex(lab.ROUTES['LAB']['Failure'], 'peer counters'):
            lab.run(self.args)
        self.e.tunnels.assert_called_once_with(0)

    def test_stalled_tun_fails_and_disconnects(self):
        self.e.connection.side_effect = [(('123', 'tun0'), (1, 2)), (('123', 'tun0'), (1, 3))]
        with self.assertRaisesRegex(Failure, 'TUN counters'):
            lab.run(self.args)
        self.e.tunnels.assert_called_once_with(0)

    def test_lingering_tun_fails_and_removes_probe(self):
        self.e.tunnels.side_effect = Failure('still active')
        with self.assertRaisesRegex(Failure, 'still active'):
            lab.run(self.args)
        self.assertIn('rm -f ' + lab.ROUTES['CLIENT'], self.e.shell.call_args.args[0])


if __name__ == '__main__':
    unittest.main()
