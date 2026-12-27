"""Offline checks for Settings revocation on the signed preview."""
from argparse import Namespace
import importlib.util
from io import StringIO
from pathlib import Path
import unittest
from unittest.mock import Mock, patch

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
        self.server = Namespace()
        self.network, self.pid, self.mode = '101', b'123', b'allow'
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
        self.enterContext(patch.object(lab, 'ui', side_effect=lambda *labels, **kw: labels[0]))

    def wait(self, predicate, seconds, message):
        lab.require(predicate(), message)

    def shell(self, command, **kwargs):
        if command == lab.APP_OP:
            return b'ACTIVATE_VPN: ' + self.mode + b'; time=+1s'
        self.events.append(command)
        if command == STOP:
            self.pid = b''
        elif command == START:
            self.pid = b'124'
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
            if labels[0] == 'FORGET':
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
        lab.exercise(self.server, GUEST)

    def test_explicit_regrant_after_cold_start_and_cancel(self):
        self.exercise()
        self.assertEqual(self.events[1:], ['Velum', 'Forget VPN', 'FORGET', STOP, START,
                                          'Подключить VPN', 'CANCEL', 'Подключить VPN',
                                          'OK', 'Отключить VPN'])
        self.assertEqual([(network, addr) for network, addr, _ in self.probes],
                         [(net, lab.LAB[key]) for net in ('101', '102') for key in ('IPV4', 'IPV6')])
        self.assertEqual(len({nonce for _, _, nonce in self.probes}), 4)
        self.guest.assert_called_with('normal', 19007)

    def test_disposable_lab_and_signed_preview_required_before_install(self):
        args = Namespace(disposable=True, preview=8)
        with patch.dict(lab.PREP, guard=Mock(side_effect=Failure('guard'))) as prep, \
                patch.dict(lab.SIGNED, candidate=Mock(side_effect=Failure('signer'))) as signed, \
                patch.dict(lab.REC['UPGRADE'], install=Mock()) as upgrade:
            for disposable, preview in [(False, 8), (True, 7), (True, 0)]:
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
            with self.assertRaisesRegex(Failure, 'preview.8'):
                lab.run(args)
            upgrade['install'].assert_not_called()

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
