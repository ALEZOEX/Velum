"""Offline recovery checks. No sockets, SDK, subprocesses or Android guest."""
import hashlib
import importlib.util
import unittest
from argparse import Namespace
from io import StringIO
from pathlib import Path
from unittest.mock import Mock, patch

spec = importlib.util.spec_from_file_location(
    'recovery', Path(__file__).resolve().parents[1] / 'test-android-signed-recovery.py')
lab = importlib.util.module_from_spec(spec)
spec.loader.exec_module(lab)
Failure = lab.LAB['Failure']
CRASH = 'am crash --user 0 app.velum'
BOOT_ID = b'abcdef00-abcd-abcd-abcd-012345678901'
FIXTURE = (BOOT_ID, b'inert')
UID_QUERY = 'pm list packages -U --uid 10123 --user 0'


DIALOG = b"""<hierarchy><node package="android">
<node package="android" resource-id="android:id/alertTitle" text="Velum keeps stopping"/>
<node package="android" resource-id="android:id/aerr_close" text="Close app" clickable="true"
 enabled="true" bounds="[10,20][30,60]"/>
<node package="android" resource-id="android:id/aerr_app_info" text="private-value"/>
</node></hierarchy>"""
HOME = b'<hierarchy><node package="launcher"/></hierarchy>'


class Recovery(unittest.TestCase):
    def setUp(self):
        for target in ('subprocess.Popen', 'socket.socket'):
            self.enterContext(patch(target, side_effect=AssertionError('Offline only')))
        self.log = self.enterContext(patch('sys.stdout', new_callable=StringIO))
        self.enterContext(patch.object(lab.time, 'sleep'))
        self.commands = []
        self.signals = []
        self.wait_for_dialog = False
        self.dialogs = iter(())
        self.taps = []
        self.enterContext(patch.dict(lab.os.environ, TMPDIR='/fixture'))
        self.local_avd = Mock()
        self.enterContext(patch.dict(lab.PREP, local_avd=self.local_avd))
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

    def shell(self, command, *, data=None):
        self.commands.append(command)
        if data is not None:
            self.assertEqual(data, FIXTURE[1])
            self.assertIn(hashlib.sha256(data).hexdigest(), command)
            self.assertIn(BOOT_ID.decode(), command)
            self.assertIn('getprop ro.boot.qemu.avd_name', command)
            self.assertIn('getprop ro.build.type', command)
            self.assertIn(f'[ "$(pidof app.velum)" = {self.pid} ]', command)
            self.assertRegex(command, rf'\nsu 0 /data/local/tmp/velum-recovery-[a-f0-9]{{32}} '
                                      rf'{self.pid} {self.uid}\n$')
            self.signals.append(self.pid)
            result = f'SIGKILL {self.pid} {self.uid} exited\n'.encode()
            self.pid += 1
            self.network += 1
            return result
        if command.startswith('uiautomator dump '):
            return next(self.dialogs, HOME)
        if 'input tap' in command:
            self.taps.append(command)
            self.assertIn(BOOT_ID.decode(), command)
            self.assertIn(f'[ "$(pidof app.velum)" = {self.pid} ]', command)
            self.assertTrue(command.endswith('input tap 20 40\n'))
            self.pid += 1
            self.network += 1
            return b''
        if command == CRASH:
            if self.wait_for_dialog and self.commands.count(CRASH) == 2:
                return b''
            self.pid += 1
            self.network += 1
            return b''
        return {
            'getprop sys.boot_completed': b'1',
            'getprop ro.product.cpu.abi': b'x86_64',
            'pm list packages -3 -u': b'package:app.velum',
            'pm list packages --show-versioncode app.velum': b'package:app.velum versionCode:19007',
            'pm list packages -U --user 0 app.velum': f'package:app.velum uid:{self.uid}'.encode(),
            lab.BOOT: BOOT_ID,
            'getprop ro.build.type': b'userdebug',
            'getprop ro.debuggable': b'1',
            UID_QUERY: b'package:app.velum uid:10123',
            lab.PID: str(self.pid).encode(),
            lab.SERVICE: (f'  * ServiceRecord{{cad u0 app.velum/.VelumVpnService}}\n'
                          f'    app=ProcessRecord{{bf2 {self.pid}:app.velum/u0a{self.service_uid}}}\n').encode()
        }[command]

    def http(self, address, nonce):
        self.assertEqual(self.server.nonce, nonce)
        self.probes.append((address, nonce))

    def connection(self):
        return (str(self.network), 'tun0'), (len(self.probes), len(self.probes))

    def exercise(self, fixture=None):
        lab.exercise(self.server, self.kind, 19007, 0, fixture=fixture)

    def boot_scenario(self, *, change=None, boot_after=b'12345678-abcd-abcd-abcd-012345678901'):
        adb_calls = []
        self.adb_calls = adb_calls

        def commands(command, *, timeout=None):
            if command in ('id -u', 'am get-current-user', 'getprop ro.build.version.sdk'):
                return {'id -u': b'2000', 'am get-current-user': b'0',
                        'getprop ro.build.version.sdk': b'34'}[command]
            if command.startswith('pm list packages -U --uid '):
                return f'package:app.velum uid:{self.uid}'.encode()
            if command == lab.BOOT and adb_calls:
                return boot_after
            return self.shell(command)

        def adb(command):
            if command == 'devices':
                return b'List of devices attached\nemulator-5560\tdevice\n'
            self.assertEqual(command, 'reboot')
            adb_calls.append(command)
            if change:
                change()
            return b''

        def wait(predicate, seconds, message):
            lab.require(predicate(), message)

        self.wait_restart = Mock()
        self.emulator = Mock()
        self.usb = Mock()
        self.usb.iterdir.return_value = []
        self.enterContext(patch.object(lab, 'Path',
                                      side_effect=lambda path: self.usb if path == '/dev/bus/usb' else Path(path)))
        self.enterContext(patch.object(lab, 'shell', side_effect=commands))
        self.enterContext(patch.dict(lab.LAB, adb=adb, emulator=self.emulator))
        self.enterContext(patch.dict(lab.LOCK, wait_restart=self.wait_restart,
                                     wait_until=wait, ready_networks=lambda: True))

    def test_signed_reboot_uses_new_boot_and_payloads_without_reopening_gui(self):
        self.boot_scenario()
        self.kind = 'always-on'
        lab.reboot(self.server, self.kind, 19007)
        self.assertEqual(self.adb_calls, ['reboot'])
        self.assertGreaterEqual(self.local_avd.call_count, 2)
        self.assertGreaterEqual(self.emulator.call_count, 2)
        self.wait_restart.assert_called_once_with(None)
        self.assertEqual([address for address, _ in self.probes],
                         [lab.LAB['IPV4'], lab.LAB['IPV6']] * 2)
        self.assertEqual(len({nonce for _, nonce in self.probes}), 4)
        self.assertFalse(any(c.startswith(('am ', 'input ')) for c in self.commands))
        self.assertIn('PASS always-on reboot', self.log.getvalue())

    def test_signed_reboot_refuses_hosted_unsigned_and_crash_modes_before_preflight(self):
        base = dict(reboot_only=True, official=True, hosted=False, policy='lockdown',
                    sigkill=False, ndk=None, disposable=True, interval=65,
                    acknowledge_crash_dialog=False, probe_reopen=False)
        with patch.dict(lab.PREP, guard=Mock()):
            for override in (dict(hosted=True), dict(official=False), dict(policy='normal'),
                             dict(sigkill=True, ndk=Path('ndk')), dict(acknowledge_crash_dialog=True)):
                with self.subTest(override=override), self.assertRaises(Failure):
                    lab.run(Namespace(**{**base, **override}))
            lab.PREP['guard'].assert_not_called()

    def test_signed_reboot_refuses_changed_local_avd_before_reboot(self):
        self.boot_scenario()
        self.kind = 'lockdown'
        self.local_avd.side_effect = [None, Failure('private guest lost')]
        with self.assertRaises(Failure):
            lab.reboot(self.server, self.kind, 19007)
        self.assertEqual(self.adb_calls, [])

    def test_signed_reboot_refuses_visible_usb_and_non_emulators(self):
        self.boot_scenario()
        self.kind = 'lockdown'
        self.usb.iterdir.return_value = ['001']
        with self.assertRaisesRegex(Failure, 'USB'):
            lab.reboot(self.server, self.kind, 19007)
        self.usb.iterdir.return_value = []
        self.emulator.side_effect = Failure('not a test guest')
        with self.assertRaisesRegex(Failure, 'test guest'):
            lab.reboot(self.server, self.kind, 19007)
        self.assertEqual(self.adb_calls, [])

    def test_signed_reboot_rejects_stale_boot(self):
        self.boot_scenario(boot_after=BOOT_ID)
        self.kind = 'lockdown'
        with self.assertRaises(Failure):
            lab.reboot(self.server, self.kind, 19007)
        self.assertEqual(self.adb_calls, ['reboot'])
        self.wait_restart.assert_not_called()
        self.assertNotIn('PASS', self.log.getvalue())

    def test_signed_reboot_rejects_replaced_uid_and_missing_lockdown(self):
        for key, value in (('kind', 'always-on'), ('uid', 10124)):
            self.uid, self.kind = 10123, 'lockdown'
            self.boot_scenario(change=lambda: setattr(self, key, value))
            with self.subTest(key=key), self.assertRaises(Failure):
                lab.reboot(self.server, self.kind, 19007)
            self.assertEqual(self.adb_calls, ['reboot'])
            self.assertNotIn('PASS', self.log.getvalue())

    def test_signed_reboot_cannot_pass_without_post_boot_ipv6(self):
        self.boot_scenario()
        self.kind = 'lockdown'

        def probes(address, nonce):
            if self.adb_calls and address == lab.LAB['IPV6']:
                raise Failure('IPv6')
            self.http(address, nonce)

        with patch.dict(lab.LAB, http=probes):
            with self.assertRaisesRegex(Failure, 'IPv6'):
                lab.reboot(self.server, self.kind, 19007)
        self.assertNotIn('PASS', self.log.getvalue())

    def test_two_crashes_without_gui_and_fresh_dual_stack_payloads(self):
        for self.kind in lab.POLICIES:
            with self.subTest(self.kind):
                self.commands.clear()
                self.probes.clear()
                self.exercise()
                self.assertEqual(self.commands.count(CRASH), 2)
                self.assertEqual([address for address, _ in self.probes],
                                 [lab.LAB['IPV4'], lab.LAB['IPV6']] * 4)
                self.assertEqual(len({nonce for _, nonce in self.probes}), 8)
        self.assertEqual(self.log.getvalue().count('UNVERIFIED direct TCP'), 2)
        self.assertNotIn('OBSERVED direct TCP denied', self.log.getvalue())

    def test_timeout_distinguishes_waiting_absent_and_replacement_without_tapping(self):
        for pid, xml, status in (
                (123, DIALOG, 'original systemDialog=velum-close'),
                ('', HOME, 'absent systemDialog=unmatched'),
                (124, b'<private-value', 'replacement systemDialog=unavailable')):
            self.pid = pid
            self.dialogs = iter([xml])
            with patch.object(lab.time, 'monotonic', side_effect=[0, 91]), \
                    self.assertRaisesRegex(Failure, 'No automatic replacement.*' + status) as error:
                lab.recover('normal', (b'123', ('101', 'tun0')))
            self.assertNotIn('private-value', str(error.exception) + self.log.getvalue())
        self.assertFalse(self.taps)

    def test_default_second_crash_times_out_without_confirmation(self):
        self.wait_for_dialog = True
        self.dialogs = iter([DIALOG, DIALOG])
        with patch.object(lab.time, 'monotonic', side_effect=[0, 1, 66, 156, 157]), \
                self.assertRaisesRegex(Failure, 'No automatic replacement.*original systemDialog=velum-close'):
            lab.exercise(self.server, self.kind, 19007, 65)
        self.assertEqual(self.commands.count(CRASH), 2)
        self.assertEqual(sum(c.startswith('uiautomator dump') for c in self.commands), 2)
        self.assertEqual([x for x, _ in self.probes], [lab.LAB['IPV4'], lab.LAB['IPV6']] * 4)
        self.assertEqual(len({n for _, n in self.probes}), 8)
        self.assertIn('OBSERVED original VPN served', self.log.getvalue())
        self.assertFalse(self.taps)
        self.assertNotIn('PASS normal crash 2', self.log.getvalue())

    def test_timeout_probe_rejects_replaced_session_or_missing_dialog(self):
        boot = lab.guest(self.kind, 19007)
        for pid, network, dialog in [(124, '101', DIALOG), (123, '103', DIALOG), (123, '101', HOME)]:
            with self.subTest(pid=pid, network=network, dialog=dialog == DIALOG):
                self.probes.clear()
                self.pid = pid
                self.dialogs = iter([dialog])
                lab.probe_stalled(self.server, self.kind, 19007, boot, (b'123', (network, 'tun0')))
                if pid != 123 or network != '101':
                    self.assertFalse(self.probes)
                self.assertNotIn('OBSERVED original VPN served', self.log.getvalue())
                self.assertFalse(self.taps)

    def test_failed_probe_preserves_timeout_and_redacts_error(self):
        self.wait_for_dialog = True
        self.dialogs = iter([DIALOG])

        def broken_http(address, nonce):
            if self.commands.count(CRASH) == 2:
                raise Failure('private-value')
            self.http(address, nonce)

        with patch.object(lab.time, 'monotonic', side_effect=[0, 1, 66, 156, 157]), \
                patch.dict(lab.LAB, http=broken_http), \
                self.assertRaisesRegex(Failure, 'No automatic replacement.*original') as error:
            lab.exercise(self.server, self.kind, 19007, 65)
        self.assertIn('UNVERIFIED original VPN', self.log.getvalue())
        self.assertNotIn('private-value', str(error.exception) + self.log.getvalue())
        self.assertFalse(self.taps)

    def test_confirmation_only_on_second_crash_once_with_fresh_probes(self):
        self.wait_for_dialog = True
        self.dialogs = iter([HOME, DIALOG, DIALOG])
        lab.exercise(self.server, self.kind, 19007, 65, acknowledge=True)
        self.assertEqual(self.commands.count(CRASH), 2)
        self.assertEqual(len(self.taps), 1)
        self.local_avd.assert_called_once_with(Path('/fixture'))
        self.assertEqual((self.pid, self.network), (125, 103))
        self.assertEqual([a for a, _ in self.probes], [lab.LAB['IPV4'], lab.LAB['IPV6']] * 4)
        self.assertEqual(len({n for _, n in self.probes}), 8)
        self.assertIn('PASS normal crash 2 (Close app confirmation required, not autonomous)', self.log.getvalue())
        self.assertNotIn('private-value', self.log.getvalue())

    def test_confirmation_requires_exact_system_controls_and_stable_target(self):
        self.wait_for_dialog = True
        for changed in (
                HOME, DIALOG.replace(b'android"', b'app.velum"'),
                DIALOG.replace(b'Velum keeps', b'Other keeps'),
                DIALOG.replace(b'Close app', b'Close app now'),
                DIALOG.replace(b'aerr_close', b'aerr_restart'),
                DIALOG.replace(b'aerr_app_info', b'aerr_close'),
                DIALOG.replace(b'alertTitle', b'title'),
                DIALOG.replace(b'enabled="true"', b'enabled="false"'),
                DIALOG.replace(b'clickable="true"', b'clickable="false"'),
                DIALOG.replace(b'[10,20]', b'[12,20]')):
            self.commands.clear()
            self.dialogs = iter([HOME, DIALOG, changed])
            with self.assertRaisesRegex(Failure, 'dialog changed'):
                lab.exercise(self.server, self.kind, 19007, 65, acknowledge=True)
            self.assertEqual(self.commands.count(CRASH), 2)
            self.assertFalse(self.taps)
        self.assertNotIn('PASS normal crash 2', self.log.getvalue())

    def test_missing_dialog_or_sigkill_cannot_pass_as_confirmed(self):
        with self.assertRaisesRegex(Failure, 'without required'):
            lab.exercise(self.server, self.kind, 19007, 65, acknowledge=True)
        with self.assertRaisesRegex(Failure, 'requires am crash'):
            lab.run(Namespace(disposable=True, interval=65, sigkill=True, ndk=Path('ndk'),
                              acknowledge_crash_dialog=True))
        self.assertFalse(self.taps)

    def test_no_confirmation_if_guest_changes_after_crash(self):
        self.wait_for_dialog = True
        self.dialogs = iter([HOME, DIALOG, DIALOG])
        self.local_avd.side_effect = lambda _: setattr(self, 'uid', 10124)
        with self.assertRaisesRegex(Failure, 'Guest or UID changed before Close app'):
            lab.exercise(self.server, self.kind, 19007, 65, acknowledge=True)
        self.assertFalse(self.taps)

    def test_failed_ipv6_after_confirmation_fails_second_cycle(self):
        def probe(address, nonce):
            if self.taps and address == lab.LAB['IPV6']:
                raise Failure('IPv6 missing')
            self.http(address, nonce)

        self.wait_for_dialog = True
        self.dialogs = iter([HOME, DIALOG, DIALOG])
        with patch.dict(lab.LAB, http=probe), self.assertRaisesRegex(Failure, 'IPv6 missing'):
            lab.exercise(self.server, self.kind, 19007, 65, acknowledge=True)
        self.assertEqual(len(self.taps), 1)
        self.assertNotIn('PASS normal crash 2', self.log.getvalue())

    def test_confirmation_does_not_reset_deadline(self):
        self.dialogs = iter([DIALOG] * 3)
        with patch.object(lab.time, 'monotonic', side_effect=[0, 88, 89, 91]), \
                self.assertRaisesRegex(Failure, 'confirmation test deadline.*tapSent=True'):
            lab.recover('normal', (b'123', ('101', 'tun0')), confirmation=(19007, (BOOT_ID, self.uid)))
        self.assertEqual(len(self.taps), 1)

    def test_no_retry_if_confirmed_dialog_does_not_close(self):
        def stalled(command):
            if 'input tap' in command:
                self.taps.append(command)
                return b''
            return self.shell(command)

        self.dialogs = iter([DIALOG] * 3)
        with patch.object(lab, 'shell', side_effect=stalled), \
                patch.object(lab.time, 'monotonic', side_effect=[0, 1, 2, 3, 91]), \
                self.assertRaisesRegex(Failure, 'process=original systemDialog=velum-close'):
            lab.recover('normal', (b'123', ('101', 'tun0')), confirmation=(19007, (BOOT_ID, self.uid)))
        self.assertEqual(len(self.taps), 1)

    def test_only_confirmed_timeout_with_no_session_is_eligible_for_reopen(self):
        with self.assertRaisesRegex(Failure, 'Reopen requires Close app mode'):
            lab.run(Namespace(disposable=True, interval=65, sigkill=False, ndk=None,
                              acknowledge_crash_dialog=False, probe_reopen=True))
        tunnels = Mock(side_effect=[[b'tun0'], []])
        links = Mock(side_effect=[{'VPN': '101'}, {}])
        with patch.object(lab, 'acknowledge_dialog') as confirm, \
                patch.object(lab, 'process', side_effect=[b'123', b'']), \
                patch.object(lab.time, 'monotonic', side_effect=[0, 1, 91]), \
                patch.dict(lab.LAB, uplinks=links, tunnels=tunnels), \
                patch.object(lab, 'crash_dialog', side_effect=[('velum-close', (20, 40)), ('unmatched', None)]), \
                self.assertRaisesRegex(lab.ClosedVPN, 'process=absent.*tapSent=True'):
            lab.recover('normal', (b'123', ('101', 'tun0')), confirmation=(19007, (BOOT_ID, self.uid)))
        confirm.assert_called_once()

    def test_reopening_after_close_never_makes_the_restart_pass(self):
        self.wait_for_dialog = True
        self.dialogs = iter([HOME])
        previous = (b'124', ('102', 'tun0'))
        with patch.object(lab, 'recover', side_effect=[None, lab.ClosedVPN('deadline')]), \
                patch.object(lab, 'probe_reopen') as reopen, \
                self.assertRaisesRegex(lab.ClosedVPN, 'deadline'):
            lab.exercise(self.server, self.kind, 19007, 65, acknowledge=True, reopen=True)
        reopen.assert_called_once_with(self.server, self.kind, 19007, (BOOT_ID, self.uid), previous)
        self.assertNotIn('PASS normal crash 2', self.log.getvalue())

    def test_reopen_only_taps_disconnected_saved_profile_and_checks_traffic(self):
        self.pid = ''
        self.network = 102
        calls = []

        def commands(command, **kwargs):
            if command.startswith('am start '):
                self.assertEqual(self.pid, '')
                self.pid = 124
                return b''
            return self.shell(command, **kwargs)

        prior = (b'123', ('101', 'tun0'))
        with patch.object(lab, 'shell', side_effect=commands), \
                patch.object(lab, 'ui', return_value='connect') as ui, \
                patch.object(lab, 'tap', side_effect=calls.append), \
                patch.dict(lab.LAB, tunnels=list, uplinks=lambda: {'WIFI': '100'}, active=Mock()):
            lab.probe_reopen(self.server, self.kind, 19007, (BOOT_ID, self.uid), prior)
        ui.assert_called_once_with('Подключить VPN', 'VPN выключен', 'VelumLab', unique=True, timeout=45)
        self.assertEqual(calls, ['connect'])
        self.assertEqual([x for x, _ in self.probes], [lab.LAB['IPV4'], lab.LAB['IPV6']])
        self.assertIn('OBSERVED manual reconnect', self.log.getvalue())

    def test_reopen_refuses_guest_or_session_change(self):
        for pid, boot in [(123, BOOT_ID), ('', b'other')]:
            self.pid = pid
            with patch.dict(lab.LAB, tunnels=list, uplinks=lambda: {'WIFI': '100'}), \
                    patch.object(lab, 'tap') as tap:
                lab.probe_reopen(self.server, self.kind, 19007, (boot, self.uid), (b'123', ('101', 'tun0')))
                tap.assert_not_called()
        self.assertFalse(any(c.startswith('am start ') for c in self.commands))
        self.assertIn('UNVERIFIED manual reconnect', self.log.getvalue())

    def test_sigkill_rechecks_local_avd_and_replacement_before_second_signal(self):
        for self.kind in lab.POLICIES:
            with self.subTest(self.kind):
                self.signals.clear()
                self.probes.clear()
                pid = self.pid
                self.exercise(FIXTURE)
                self.assertEqual(self.signals, [pid, pid + 1])
                self.assertNotIn(CRASH, self.commands)
                self.assertEqual([a for a, _ in self.probes], [lab.LAB['IPV4'], lab.LAB['IPV6']] * 4)
                self.assertEqual(len({n for _, n in self.probes}), 8)
                self.assertIn(f'PASS {self.kind} SIGKILL 2', self.log.getvalue())
        self.assertEqual(self.local_avd.call_count, 6)

    def test_hosted_requires_official_sigkill_and_dispatch_before_candidate(self):
        flags = ['--disposable', '--hosted', '--previous', 'old.apk', '--apk', 'new.apk',
                 '--preview', '8', '--policy', 'lockdown']
        parser = lab.recovery_parser()
        with patch.dict(lab.SIGNED, candidate=Mock(side_effect=Failure('signer'))) as signed:
            for extra in (['--official'], ['--sigkill', '--ndk', 'ndk']):
                with self.assertRaisesRegex(Failure, '--hosted requires'):
                    lab.run(parser.parse_args(flags + extra))
            args = parser.parse_args(flags + ['--official', '--sigkill', '--ndk', 'ndk'])
            with patch.dict(lab.os.environ, RUNNER_ENVIRONMENT='self-hosted'), \
                    self.assertRaisesRegex(lab.PREP['LAB']['Failure'], 'hosted'):
                lab.run(args)
            signed['candidate'].assert_not_called()
            with patch.dict(lab.PREP, guard=Mock()) as prep, self.assertRaisesRegex(Failure, 'signer'):
                lab.run(args)
                prep['guard'].assert_called_once_with(disposable_local=False)
            signed['candidate'].assert_called_once_with(args)

    def test_hosted_signals_both_replacements_under_lockdown(self):
        self.kind = "lockdown"
        with patch.dict(lab.os.environ, lab.PREP["HOSTED"]):
            lab.exercise(self.server, self.kind, 19007, 65, fixture=FIXTURE, hosted=True)
        self.assertEqual(self.signals, [123, 124])
        self.local_avd.assert_not_called()

    def test_hosted_refuses_lost_isolation_before_signal(self):
        with patch.dict(lab.os.environ, lab.PREP["HOSTED"]), patch.dict(
                lab.PREP["PEER"], isolation=Mock(side_effect=Failure("isolation"))), \
                self.assertRaisesRegex(Failure, "isolation"):
            lab.sigkill(FIXTURE, (BOOT_ID, self.uid), self.pid, hosted=True)
        self.assertFalse(self.signals)

    def test_hosted_rechecks_dispatch_before_second_signal(self):
        self.kind = 'lockdown'
        with patch.dict(lab.os.environ, lab.PREP['HOSTED']), \
                patch.object(lab.time, 'sleep', side_effect=lambda _: lab.os.environ.update(
                    GITHUB_EVENT_NAME='push')), self.assertRaisesRegex(Failure, 'hosted'):
            lab.exercise(self.server, self.kind, 19007, 65, fixture=FIXTURE, hosted=True)
        self.assertEqual(self.signals, [123])
        self.local_avd.assert_not_called()

    def test_sigkill_requires_paired_flags_and_userdebug_before_build(self):
        for enabled, ndk in ((False, Path('ndk')), (True, None)):
            with self.assertRaisesRegex(Failure, 'Supply'):
                lab.run(Namespace(disposable=True, interval=0, sigkill=enabled, ndk=ndk))
        with patch.object(lab, 'shell', return_value=b'user'), self.assertRaisesRegex(Failure, 'userdebug'):
            lab.kill_fixture(Path('ndk'))

    def test_sigkill_builds_only_embedded_source(self):
        def compile_fixture(command, **kwargs):
            self.assertEqual(command[0].name, 'x86_64-linux-android34-clang')
            self.assertEqual(kwargs['input'], lab.KILL_SOURCE.encode())
            self.assertTrue(kwargs['check'])
            command[-1].write_bytes(FIXTURE[1])

        with patch('subprocess.run', side_effect=compile_fixture):
            self.assertEqual(lab.kill_fixture(Path('ndk')), FIXTURE)

    def test_changed_boot_shared_uid_or_lost_isolation_prevents_signal(self):
        with self.assertRaisesRegex(Failure, 'Guest changed'):
            self.exercise((b'0' * 36, FIXTURE[1]))
        with patch.object(lab, 'shell', side_effect=lambda c, **kw:
                          b'package:app.velum uid:10123\npackage:other uid:10123'
                          if c == UID_QUERY else self.shell(c, **kw)), self.assertRaisesRegex(Failure, 'package'):
            self.exercise(FIXTURE)
        self.local_avd.side_effect = Failure('isolation')
        with self.assertRaisesRegex(Failure, 'isolation'):
            self.exercise(FIXTURE)
        self.assertFalse(self.signals)
        self.assertNotIn(CRASH, self.commands)

    def test_no_retry_or_recovery_on_missing_or_stale_acknowledgement(self):
        for reply in (b'', b'SIGKILL 122 10123 exited\n', b'SIGKILL 123 10124 exited\n'):
            with patch.object(lab, 'shell', side_effect=lambda c, reply=reply, **kw:
                              reply if kw else self.shell(c)) as shell, patch.object(lab, 'recover') as recover:
                with self.assertRaisesRegex(Failure, 'Unconfirmed'):
                    self.exercise(FIXTURE)
                self.assertEqual(sum(bool(c.kwargs) for c in shell.call_args_list), 1)
                recover.assert_not_called()
        self.assertNotIn(CRASH, self.commands)

    def test_failed_signal_command_stops_even_if_process_was_replaced(self):
        def interrupted(command, **kwargs):
            result = self.shell(command, **kwargs)
            if kwargs:
                raise Failure('adb shell failed')
            return result

        with patch.object(lab, 'shell', side_effect=interrupted), self.assertRaisesRegex(Failure, 'adb'):
            self.exercise(FIXTURE)
        self.assertEqual(self.signals, [123])
        self.assertNotIn(CRASH, self.commands)
        self.assertNotIn('PASS', self.log.getvalue())

    def test_fresh_guest_and_certificate_required_before_install(self):
        args = Namespace(disposable=True, interval=0, sigkill=False, ndk=None,
                         acknowledge_crash_dialog=False, probe_reopen=False)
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
                         patch.dict(lab.LOCK, policy=Mock(side_effect=[self.policy(), (b'app.velum', b'1')] * 2)),
                         patch.object(self, 'uid', 1000), patch.object(self, 'service_uid', 21),
                         patch.object(self, 'pid', '123 456')):
            with override:
                for fixture in (FIXTURE, None):
                    with self.assertRaises(Failure):
                        self.exercise(fixture)
            self.assertFalse(self.signals)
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
                    patch.dict(lab.LOCK, direct_tcp=Mock(return_value=result)):
                if result.startswith(b'timeout'):
                    with self.assertRaisesRegex(lab.LOCK['lab']['Failure'], 'Missing explicit'):
                        lab.recover(self.kind, (b'99', ('55', 'tun0')))
                else:
                    lab.recover(self.kind, (b'99', ('55', 'tun0')))
                self.assertEqual('OBSERVED direct TCP denied' in self.log.getvalue(), confirmed)


if __name__ == '__main__':
    unittest.main()
