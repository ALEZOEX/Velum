"""Offline recovery checks. No sockets, SDK, subprocesses or Android guest."""
from argparse import Namespace
import importlib.util
from io import StringIO
from pathlib import Path
import unittest
from unittest.mock import Mock, patch

spec = importlib.util.spec_from_file_location(
    'recovery', Path(__file__).resolve().parents[1] / 'test-android-signed-recovery.py')
lab = importlib.util.module_from_spec(spec)
spec.loader.exec_module(lab)
Failure = lab.LAB['Failure']
CRASH = 'am crash --user 0 app.velum'


class Recovery(unittest.TestCase):
    def setUp(self):
        for target in ('subprocess.Popen', 'socket.socket'):
            self.enterContext(patch(target, side_effect=AssertionError('Offline only')))
        self.log = self.enterContext(patch('sys.stdout', new_callable=StringIO))
        self.enterContext(patch.object(lab.time, 'sleep'))
        self.commands = []
        self.probes = []
        self.pid, self.network = 123, 101
        self.uid, self.service_uid = 10123, 123
        self.kind = 'normal'
        self.server = Namespace()
        self.enterContext(patch.object(lab, 'shell', side_effect=self.shell))
        self.enterContext(patch.dict(lab.PREP['PEER'], isolation=Mock()))
        self.enterContext(patch.dict(lab.LOCK, policy=self.policy))
        self.enterContext(patch.dict(lab.ROUTES, connection=self.connection))
        self.enterContext(patch.dict(lab.LAB, http=self.http, tunnels=lambda: [b'tun0'],
                                     uplinks=lambda: {'VPN': str(self.network)},
                                     adb=lambda _: b'List of devices attached\nemulator-5560\tdevice\n'))

    def policy(self):
        return {'normal': (b'null', b'null'), 'always-on': (b'app.velum', b'0'),
                'lockdown': (b'app.velum', b'1')}[self.kind]

    def shell(self, command):
        self.commands.append(command)
        if command == CRASH:
            self.pid += 1
            self.network += 1
            return b''
        return {
            'getprop sys.boot_completed': b'1',
            'getprop ro.product.cpu.abi': b'x86_64',
            'pm list packages -3 -u': b'package:app.velum',
            'pm list packages --show-versioncode app.velum': b'package:app.velum versionCode:19007',
            'pm list packages -U --user 0 app.velum': f'package:app.velum uid:{self.uid}'.encode(),
            lab.BOOT: b'abcdef00-abcd-abcd-abcd-012345678901',
            lab.PID: str(self.pid).encode(),
            lab.SERVICE: (f'  * ServiceRecord{{cad u0 app.velum/.VelumVpnService}}\n'
                          f'    app=ProcessRecord{{bf2 {self.pid}:app.velum/u0a{self.service_uid}}}\n').encode()
        }[command]

    def http(self, address, nonce):
        self.assertEqual(self.server.nonce, nonce)
        self.probes.append((address, nonce))

    def connection(self):
        return (str(self.network), 'tun0'), (len(self.probes), len(self.probes))

    def exercise(self):
        lab.exercise(self.server, self.kind, 19007, 0)

    def test_two_crashes_without_gui_and_fresh_dual_stack_payloads(self):
        for self.kind in lab.POLICIES:
            with self.subTest(self.kind):
                self.commands.clear()
                self.probes.clear()
                self.exercise()
                self.assertEqual(self.commands.count(CRASH), 2)
                self.assertEqual([address for address, _ in self.probes],
                                 [lab.LAB['IPV4'], lab.LAB['IPV6']] * 4)
                self.assertEqual(len(set(nonce for _, nonce in self.probes)), 8)
        self.assertEqual(self.log.getvalue().count('UNVERIFIED direct TCP'), 2)
        self.assertNotIn('OBSERVED direct TCP denied', self.log.getvalue())

    def test_fresh_guest_and_certificate_required_before_install(self):
        args = Namespace(disposable=True, interval=0)
        with patch.dict(lab.PREP, guard=Mock(side_effect=Failure('guard'))) as prep, \
                patch.dict(lab.SIGNED, candidate=Mock(side_effect=Failure('signer'))) as signed:
            with self.assertRaisesRegex(Failure, 'guard'):
                lab.run(args)
            signed['candidate'].assert_not_called()
            prep['guard'].side_effect = None
            with self.assertRaisesRegex(Failure, 'signer'):
                lab.run(args)
            prep['guard'].assert_called_with(disposable_local=True)

    def test_wrong_device_policy_or_guest_stops_before_crash(self):
        for override in (patch.dict(lab.LAB, adb=lambda _: b'List of devices attached\nphone\tdevice'),
                         patch.dict(lab.LOCK, policy=lambda: (b'other', b'0')),
                         patch.dict(lab.LOCK, policy=Mock(side_effect=[self.policy(), (b'app.velum', b'1')])),
                         patch.object(self, 'uid', 1000), patch.object(self, 'service_uid', 21),
                         patch.object(self, 'pid', '123 456')):
            with override, self.assertRaises(Failure):
                self.exercise()
            self.assertNotIn(CRASH, self.commands)

    def test_same_pid_or_network_is_not_recovery(self):
        for previous in [(b'123', ('99', 'tun0')), (b'321', ('101', 'tun0'))]:
            with patch.object(lab.time, 'monotonic', side_effect=[0, 0, 2]), \
                    self.assertRaisesRegex(Failure, 'No automatic replacement'):
                lab.recover('normal', previous, seconds=1)
            with self.assertRaisesRegex(Failure, 'Stale'):
                lab.traffic(self.server, self.uid, previous)

    def test_no_pass_if_owner_changes_during_traffic_or_one_counter_stalls(self):
        def changed_owner(*args):
            self.pid += 1
            self.http(*args)

        with patch.dict(lab.LAB, http=changed_owner), self.assertRaisesRegex(Failure, 'owner changed'):
            self.exercise()
        with patch.dict(lab.ROUTES, connection=lambda: (('101', 'tun0'), (1, len(self.probes)))), \
                self.assertRaisesRegex(Failure, 'counters'):
            self.exercise()
        self.assertNotIn(CRASH, self.commands)

    def test_lockdown_requires_explicit_denial_between_samples(self):
        self.kind = 'lockdown'
        for result, returned, confirmed in [(b'nc: connect: Permission denied\nNC=1', [], True),
                                            (b'nc: connect: Permission denied\nNC=1', [1], False),
                                            (b'timeout\nNC=1', [], False)]:
            self.log.seek(0)
            self.log.truncate()
            with patch.dict(lab.LAB, tunnels=Mock(side_effect=[[], returned, [1]])), \
                    patch.dict(lab.LOCK, direct_tcp=lambda: result):
                if result.startswith(b'timeout'):
                    with self.assertRaisesRegex(lab.LOCK['lab']['Failure'], 'Missing explicit'):
                        lab.recover(self.kind, (b'99', ('55', 'tun0')))
                else:
                    lab.recover(self.kind, (b'99', ('55', 'tun0')))
                self.assertEqual('OBSERVED direct TCP denied' in self.log.getvalue(), confirmed)


if __name__ == '__main__':
    unittest.main()
