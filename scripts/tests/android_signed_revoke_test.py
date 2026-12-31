"""Offline checks for Settings revocation on the signed preview."""
from argparse import Namespace
import importlib.util
from io import StringIO
from pathlib import Path
import unittest
from unittest.mock import MagicMock, Mock, call, patch

spec = importlib.util.spec_from_file_location(
    'revoke', Path(__file__).resolve().parents[1] / 'test-android-signed-revoke.py')
lab = importlib.util.module_from_spec(spec)
spec.loader.exec_module(lab)
Failure = lab.LAB['Failure']
GUEST = (b'boot-id', 10123)
STOP = 'am force-stop --user 0 app.velum'
START = 'am start -W -n app.velum/.MainActivity'


class Revoke(unittest.TestCase):
    def setUp(self):
        for target in ('subprocess.Popen', 'socket.socket'):
            self.enterContext(patch(target, side_effect=AssertionError('Offline only')))
        self.enterContext(patch('sys.stdout', new_callable=StringIO))
        self.events = []
        self.probes = []
        self.server = Mock()
        self.network, self.pid, self.mode = '101', b'123', b'allow'
        self.resume_labels = ['Подключить VPN', 'Ошибка подключения',
                              'Разрешение VPN отозвано.', 'VelumLab']
        self.replacement = '102'
        self.forget_mode = b'ignore'
        self.guest = Mock(return_value=GUEST)
        self.owner = Mock(side_effect=lambda uid: self.pid)
        self.enterContext(patch.dict(lab.REC, guest=self.guest, owner=self.owner,
                                     process=lambda: self.pid))
        self.enterContext(patch.dict(lab.REC['traffic'].__globals__, owner=self.owner))
        self.enterContext(patch.dict(lab.REC['ROUTES'], connection=self.connection))
        self.enterContext(patch.dict(lab.LAB, http=self.http, active=Mock(),
                                     tunnels=lambda: [b'tun0'] if self.network else [],
                                     uplinks=lambda: {'WIFI': '100', **({'VPN': self.network}
                                                                        if self.network else {})}))
        self.enterContext(patch.dict(lab.LOCK, wait_until=self.wait))
        self.enterContext(patch.dict(lab.PREP, system_ui=self.system_ui))
        self.enterContext(patch.dict(lab.PREP['LAB'], tap=lambda node: self.tap(node['text'])))
        self.enterContext(patch.object(lab, 'shell', side_effect=self.shell))
        self.enterContext(patch.object(lab, 'tap', side_effect=self.tap))
        self.enterContext(patch.object(lab, 'ui', side_effect=self.ui))

    def ui(self, *labels, **kwargs):
        if self.events[-2:] == ['FORGET', START]:
            matcher = lab.LAB['wait_ui']
            with patch.dict(matcher.__globals__, shell=self.resume_dump), \
                    patch.object(matcher.__globals__['time'], 'monotonic', side_effect=[0, 1, 16]), \
                    patch.object(matcher.__globals__['time'], 'sleep'):
                return matcher(*labels, **kwargs)
        return labels[0]

    def wait(self, predicate, seconds, message):
        lab.require(predicate(), message)

    def shell(self, command, **kwargs):
        if command == lab.APP_OP:
            return b'ACTIVATE_VPN: ' + self.mode + b'; time=+1s'
        self.events.append(command)
        if command == STOP:
            self.pid = b''
        elif command == START:
            self.pid = self.pid or b'124'
        else:
            self.assertEqual(command, 'am start -W -a android.settings.VPN_SETTINGS')
        return b''

    def connection(self):
        return (self.network, 'tun0'), (len(self.probes), len(self.probes))

    def http(self, address, nonce):
        self.assertEqual(nonce, self.server.nonce)
        self.probes.append((self.network, address, nonce))

    def system_ui(self, package, *labels, resource=None):
        if package == 'com.android.settings':
            self.assertIn('Velum', labels)
            if resource == ':id/settings_button':
                self.assertEqual(labels, ('Velum', 'Connected'))
            elif labels[0] == 'Forget VPN':
                self.assertIn('Always-on VPN', labels)
                self.assertIn('Block connections without VPN', labels)
            elif labels[0] == 'FORGET':
                self.assertEqual(resource, 'android:id/button2')
            return {'text': labels[0]}
        self.assertEqual(package, 'com.android.vpndialogs')
        self.assertIn('Connection request', labels)
        return {'text': {'android:id/button2': 'CANCEL', 'android:id/button1': 'OK'}[resource]}

    def tap(self, target):
        if isinstance(target, dict):
            target = target['text']
        self.events.append(target)
        if target == 'FORGET':
            self.network, self.mode = None, self.forget_mode
        elif target == 'OK':
            self.network, self.mode = self.replacement, b'allow'
        elif target == 'Отключить VPN':
            self.network = None

    def exercise(self):
        lab.exercise(self.server, GUEST, 19007)

    def test_explicit_regrant_after_cold_start_and_cancel(self):
        self.exercise()
        self.assertEqual(self.events[1:], ['Velum', 'Forget VPN', 'FORGET', START, STOP, START,
                                          'Подключить VPN', 'CANCEL', 'Подключить VPN',
                                          'OK', 'Отключить VPN'])
        self.assertEqual([(network, addr) for network, addr, _ in self.probes],
                         [(net, lab.LAB[key]) for net in ('101', '102') for key in ('IPV4', 'IPV6')])
        self.assertEqual(len({nonce for _, _, nonce in self.probes}), 4)
        self.guest.assert_called_with('normal', 19007)

    def resume_dump(self, command):
        self.assertIn('uiautomator dump', command)
        self.assertEqual(self.events[-2:], ['FORGET', START])
        nodes = ''.join(f'<node package="app.velum" content-desc="{label}"/>'
                        for label in self.resume_labels)
        return f'<hierarchy>{nodes}</hierarchy>'.encode()

    def test_resume_requires_consistent_home_screen_before_force_stop(self):
        # Exercise the actual LAB matcher against a frozen accessibility tree.
        for labels in [['Отключить VPN', 'Туннель запущен', 'VelumLab'],
                       ['Подключить VPN', 'VelumLab'], ['Подключить VPN', 'VPN выключен', 'VelumLab'],
                       ['Подключить VPN', 'Ошибка подключения', 'VelumLab'],
                       self.resume_labels[:-1], [*self.resume_labels, 'Статус VPN неизвестен'],
                       [*self.resume_labels, 'Соединение проверено'],
                       [*self.resume_labels, 'Отключить VPN']]:
            self.events.clear()
            self.network, self.mode = '101', b'allow'
            with self.subTest(labels=labels), patch.object(self, 'resume_labels', labels), \
                    self.assertRaisesRegex(Failure, 'Timed out'):
                self.exercise()
            self.assertNotIn(STOP, self.events)

    def test_resume_rejects_process_restart_regrant_or_new_tunnel(self):
        for field, value, reason in [('pid', b'999', 'restarted'), ('mode', b'allow', 'revoked VPN'),
                                     ('network', '102', 'revoked VPN')]:
            self.events.clear()
            self.pid, self.network, self.mode = b'123', '101', b'allow'
            with self.subTest(field=field), patch.object(lab, 'ui', side_effect=lambda *args, **kw:
                    setattr(self, field, value)), self.assertRaisesRegex(Failure, reason):
                self.exercise()
            self.assertEqual(self.events[-2:], ['FORGET', START])

    def test_disposable_lab_and_signed_preview_required_before_install(self):
        args = Namespace(disposable=True, preview=8, hosted=False, official=False)
        with patch.dict(lab.PREP, guard=Mock(side_effect=Failure('guard'))) as prep, \
                patch.dict(lab.SIGNED, candidate=Mock(side_effect=Failure('signer'))) as signed, \
                patch.dict(lab.REC['UPGRADE'], install=Mock()) as upgrade:
            for disposable, preview in [(False, 8), (True, 7), (True, 0), (True, 99)]:
                with self.assertRaises(Failure):
                    lab.run(Namespace(disposable=disposable, preview=preview))
            prep['guard'].assert_not_called()
            with self.assertRaisesRegex(Failure, 'guard'):
                lab.run(args)
            signed['candidate'].assert_not_called()
            prep['guard'].side_effect = None
            with self.assertRaisesRegex(Failure, 'signer'):
                lab.run(args)
            prep['guard'].assert_called_with(disposable_local=True)
            signed['candidate'].side_effect = None
            signed['candidate'].return_value = ('apk', 19006)
            with self.assertRaisesRegex(Failure, 'Unexpected preview code'):
                lab.run(args)
            upgrade['install'].assert_not_called()

    def hosted_args(self, *options):
        return lab.revoke_parser().parse_args([
            '--disposable', '--hosted', '--previous', 'preview8.apk',
            '--apk', 'preview9.apk', '--preview', '9', *options])

    def test_hosted_requires_official_and_dispatch_before_apk_checks(self):
        with patch.dict(lab.SIGNED, candidate=Mock()) as signed, patch.dict('os.environ', {}, clear=True):
            with self.assertRaisesRegex(Failure, '--hosted requires --official'):
                lab.run(self.hosted_args())
            with self.assertRaisesRegex(lab.PREP['LAB']['Failure'], 'hosted Velum Android dispatch'):
                lab.run(self.hosted_args('--official'))
            signed['candidate'].assert_not_called()

    def test_hosted_uses_official_pair_and_checks_installed_code_through_disconnect(self):
        args = self.hosted_args('--official')
        # Existing paths for strict resolution. APK inspection is mocked.
        args.previous, args.apk = Path(__file__), Path(lab.__file__)
        old, new = args.previous.resolve(), args.apk.resolve()
        signed = lab.SIGNED['SIGNED']
        server = MagicMock()
        server.__enter__.return_value = self.server
        with patch.dict(lab.PREP, guard=Mock()) as prep, \
                patch.dict(lab.SIGNED['CHECK'], check_apk=Mock()) as check, \
                patch.dict(signed, verify_adjacent=Mock(return_value=(19007, 19008))) as pair, \
                patch.dict(lab.REC['UPGRADE'], install=Mock()) as upgrade, \
                patch.dict(lab.REC, configure=Mock()), patch.object(lab.threading, 'Thread'), \
                patch.object(lab.peer, 'isolated', return_value=True), \
                patch.object(lab.peer, 'Server', return_value=server):
            lab.run(args)
            prep['guard'].assert_called_once_with(disposable_local=False)
            self.assertEqual(check['check_apk'].call_args_list,
                             [call(path, release=True, abi='x86_64') for path in (old, new)])
            pair['verify_adjacent'].assert_called_once_with(old, new, 9, official=True)
            upgrade['install'].assert_called_once_with(new, 19008, replace=False)
            self.assertGreater(self.guest.call_count, 4)
            self.assertEqual(set(item.args for item in self.guest.call_args_list), {('normal', 19008)})
            self.assertEqual(len(self.probes), 4)

    def test_changed_version_after_ok_blocks_new_traffic(self):
        def guest(policy, code):
            if 'OK' in self.events:
                raise Failure('Unexpected guest or package')
            return GUEST

        self.guest.side_effect = guest
        with self.assertRaisesRegex(Failure, 'Unexpected guest'):
            self.exercise()
        self.assertEqual(len(self.probes), 2)
        self.assertNotIn('Отключить VPN', self.events)

    def test_changed_guest_or_owner_blocks_forget(self):
        for changed in [(b'other', 10123), (GUEST[0], 10124)]:
            self.guest.side_effect = [GUEST, changed]
            with self.assertRaisesRegex(Failure, 'Guest'):
                self.exercise()
        self.guest.side_effect = None
        self.owner.side_effect = [self.pid, self.pid, b'999']
        with self.assertRaisesRegex(Failure, 'VPN changed'):
            self.exercise()
        self.assertNotIn('FORGET', self.events)

    def test_tunnel_loss_alone_or_unreadable_networks_do_not_prove_revoke(self):
        self.forget_mode = b'allow'
        with self.assertRaisesRegex(Failure, 'not revoked'):
            self.exercise()
        self.assertNotIn(STOP, self.events)
        for links in ({}, {'VPN': '102', 'WIFI': '100'}):
            with patch.dict(lab.LAB, uplinks=lambda: links):
                self.assertFalse(lab.idle())
        with patch.dict(lab.LAB, tunnels=lambda: [b'tun0']):
            self.assertFalse(lab.idle())

    def test_cancel_cannot_grant_permission(self):
        def tap(target):
            self.tap(target)
            if target == 'CANCEL':
                self.mode = b'allow'

        with patch.dict(lab.PREP['LAB'], tap=lambda node: tap(node['text'])), \
                self.assertRaisesRegex(Failure, 'revoked VPN'):
            self.exercise()
        self.assertNotIn('OK', self.events)

    def test_network_must_be_new_after_ok(self):
        self.replacement = self.network
        with self.assertRaisesRegex(Failure, 'Stale'):
            self.exercise()
        self.assertEqual(len(self.probes), 2)


if __name__ == '__main__':
    unittest.main()
