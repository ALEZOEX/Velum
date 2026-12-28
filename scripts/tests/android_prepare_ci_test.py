"""Offline guard and UI checks for the disposable AOSP fixture. No ADB."""
import importlib.util
from contextlib import contextmanager
from io import BytesIO
from itertools import count
import json
import os
from pathlib import Path
from tempfile import TemporaryDirectory
import unittest
from unittest.mock import Mock, call, patch
import zipfile


spec = importlib.util.spec_from_file_location(
    'prepare', Path(__file__).resolve().parents[1] / 'test-android-prepare-ci.py')
ci = importlib.util.module_from_spec(spec)
spec.loader.exec_module(ci)
Failure = ci.LAB['Failure']


class PrepareTests(unittest.TestCase):
    registration = ('simReady=True hasRadio=True ethernet=True activeSubscription=yes '
                    'dataEnabled=yes dataState=uninitialized packetRegistration=in-service')

    def setUp(self):
        deny = patch('subprocess.Popen', side_effect=AssertionError('Offline tests only'))
        deny.start()
        self.addCleanup(deny.stop)

    def test_only_hosted_velum_dispatch_can_reach_isolation(self):
        with patch.dict(ci.PEER, isolation=self.fail):
            for key in ci.HOSTED:
                with self.subTest(key=key), patch.dict(os.environ, {**ci.HOSTED, key: 'other'},
                                                       clear=True), self.assertRaises(Failure):
                    ci.guard()

    def test_signed_handoff_provisions_a_guarded_socks_witness_only_during_preparation(self):
        events = []

        @contextmanager
        def witness():
            events.append('listening')
            try:
                yield
            finally:
                events.append('closed')

        def prepare():
            self.assertEqual(events, ['guard', 'listening'])
            events.append('probe')

        with patch.object(ci, 'guard', side_effect=lambda: events.append('guard')), \
                patch.object(ci.runpy, 'run_path', return_value={'route_peer': witness}), \
                patch.object(ci, 'prepare_uplinks', side_effect=prepare) as preflight:
            ci.prepare_hosted_handoff()
            self.assertEqual(events, ['guard', 'listening', 'probe', 'closed'])
            events.clear()
            preflight.side_effect = Failure('no network')
            with self.assertRaisesRegex(Failure, 'no network'):
                ci.prepare_hosted_handoff()
            self.assertEqual(events, ['guard', 'listening', 'closed'])

        with patch.object(ci, 'guard', side_effect=Failure('not isolated')), \
                patch.object(ci.runpy, 'run_path', side_effect=self.fail), self.assertRaises(Failure):
            ci.prepare_hosted_handoff()

    def test_no_adb_before_strict_namespace_guard(self):
        with patch.dict(os.environ, ci.HOSTED, clear=True), patch.dict(ci.LAB, adb=self.fail), \
                patch.dict(ci.PEER, isolation=Mock(side_effect=ci.PEER['Failure']('isolation'))), \
                self.assertRaisesRegex(ci.PEER['Failure'], 'isolation'):
            ci.guard()

    def test_manual_mode_rejects_ci_and_overrides_before_isolation(self):
        env = dict(TMPDIR='/lab', HOME='/lab/home', ANDROID_AVD_HOME='/lab/avd')
        with patch.dict(ci.PEER, isolation=self.fail), patch.dict(ci.LAB, adb=self.fail):
            for key in (*ci.HOSTED, 'CI', 'GITHUB_JOB', 'ANDROID_SERIAL', 'ADB_VENDOR_KEYS',
                        'ADB_SERVER_SOCKET', 'ANDROID_ADB_SERVER_PORT', 'ANDROID_USER_HOME',
                        'ANDROID_EMULATOR_HOME', 'HOME', 'ANDROID_AVD_HOME'):
                with self.subTest(key=key), patch.dict(os.environ, {**env, key: 'other'}, clear=True), \
                        self.assertRaises(Failure):
                    ci.guard(True)
            with patch.dict(os.environ, env, clear=True), self.assertRaises(Failure):
                ci.guard()

    def test_manual_requires_absolute_debug_apk_before_radio_changes(self):
        with TemporaryDirectory() as work, patch.object(ci, 'prepare_uplinks', self.fail):
            apk = Path(work) / 'release.apk'
            with zipfile.ZipFile(apk, 'w') as archive:
                archive.writestr('AndroidManifest.xml', b'app.velum.MainActivity .VelumVpnService')
            for invalid in (apk, Path('relative.apk'), Path(work), apk.with_name('missing.apk')):
                with self.subTest(path=invalid), self.assertRaises(Failure):
                    ci.run(invalid, True)

    def test_manual_fresh_private_avd_only(self):
        with TemporaryDirectory() as work, patch.object(ci, 'local_processes') as processes, \
                patch('subprocess.check_output', return_value=b'9999999999\n' * 4) as stat:
            tmp = Path(work)
            guest = tmp / 'avd/VelumLab.avd'
            for folder in (tmp / 'home', tmp / 'avd', guest):
                folder.mkdir(mode=0o700)
            for path in (tmp / 'avd/VelumLab.ini', guest / 'config.ini', guest / 'userdata-qemu.img'):
                path.touch()
            ci.local_avd(tmp)
            stat.return_value = b'9999999999\n' * 3 + b'1'
            with self.assertRaisesRegex(Failure, 'fresh'):
                ci.local_avd(tmp)
            (tmp / 'avd/other.ini').touch()
            with self.assertRaisesRegex(Failure, 'only VelumLab'):
                ci.local_avd(tmp)
            (tmp / 'avd').chmod(0o755)
            with self.assertRaisesRegex(Failure, 'private'):
                ci.local_avd(tmp)
            processes.assert_called_once_with(tmp)

    def test_manual_requires_own_sdk_processes_with_matching_listeners_and_data(self):
        with TemporaryDirectory() as work:
            tmp = Path(work)
            proc = tmp / 'proc'
            (proc / 'net').mkdir(parents=True)
            (proc / 'net/tcp').write_text('header\n0: 0100007F:13AD 0 0A 0 0 0 0 0 10\n'
                                          '1: 0100007F:15B8 0 0A 0 0 0 0 0 11\n')
            env = dict(ANDROID_HOME=str(tmp), TMPDIR=str(tmp), HOME=str(tmp / 'home'),
                       ANDROID_AVD_HOME=str(tmp / 'avd'), PATH=str(tmp / 'platform-tools'))
            (proc / 'self/ns').mkdir(parents=True)
            for ns in ('pid', 'mnt', 'user', 'net'):
                (proc / 'self/ns' / ns).touch()
            for pid, binary in [('10', 'platform-tools/adb'), ('11', 'emulator/qemu/linux-x86_64/qemu-system-x86_64')]:
                exe = tmp / binary
                exe.parent.mkdir(parents=True)
                exe.touch(mode=0o700)
                process = proc / pid
                (process / 'fd').mkdir(parents=True)
                (process / 'exe').symlink_to(exe)
                (process / 'ns').symlink_to(proc / 'self/ns')
                (process / 'environ').write_bytes(b'\0'.join(f'{k}={v}'.encode() for k, v in env.items()))
                (process / 'fd/1').symlink_to(f'socket:[{pid}]')
            image = proc / '11/fd/2'
            image.symlink_to(tmp / 'avd/VelumLab.avd/userdata-qemu.img.qcow2')
            with patch.dict(os.environ, env, clear=True):
                ci.local_processes(tmp, proc)
                image.unlink()
                with self.assertRaisesRegex(Failure, 'userdata'):
                    ci.local_processes(tmp, proc)
                image.symlink_to(tmp / 'avd/VelumLab.avd/userdata-qemu.img')
                (proc / '10/fd/1').unlink()
                with self.assertRaisesRegex(Failure, 'listeners'):
                    ci.local_processes(tmp, proc)
                (proc / '10/exe').unlink()
                with self.assertRaisesRegex(Failure, 'one private'):
                    ci.local_processes(tmp, proc)

    def test_only_empty_api34_avd(self):
        answers = {
            'id -u': b'2000', 'am get-current-user': b'0', 'getprop sys.boot_completed': b'1',
            'getprop ro.build.version.sdk': b'34', 'getprop ro.product.cpu.abi': b'x86_64',
            'pm list packages -u': b'package:android\npackage:com.android.settings\n'
                                  b'package:com.android.vpndialogs\npackage:com.android.documentsui\n'
                                  b'package:com.android.permissioncontroller\n',
            'pm list packages -3 -u': b'', 'settings get secure always_on_vpn_app': b'null',
            'settings get secure always_on_vpn_lockdown': b'null',
        }
        adb = Mock(return_value=b'List of devices attached\nemulator-5560\tdevice\n\n')
        with patch.dict(os.environ, ci.HOSTED, clear=True), patch.dict(ci.PEER, isolation=Mock()), \
                patch.object(ci, 'shell', side_effect=answers.__getitem__), \
                patch.dict(ci.LAB, adb=adb, emulator=Mock(), tunnels=list, uplinks=dict):
            ci.guard()
            local = dict(TMPDIR='/lab', HOME='/lab/home', ANDROID_AVD_HOME='/lab/avd')
            with patch.dict(os.environ, local, clear=True), patch.object(ci, 'local_avd') as check, \
                    patch.object(Path, 'exists', return_value=False):
                ci.guard(True)
                with patch.dict(answers, {'pm list packages -3 -u': b'package:other'}), self.assertRaises(Failure):
                    ci.guard(True)
                with patch.dict(ci.LAB, uplinks=lambda: {'VPN': '7'}), self.assertRaises(Failure):
                    ci.guard(True)
                with patch.dict(answers, {'settings get secure always_on_vpn_app': b'other'}), self.assertRaises(Failure):
                    ci.guard(True)
                self.assertEqual(check.call_count, 4)
                with patch.dict(ci.PEER, isolation=Mock(side_effect=Failure('isolation'))), self.assertRaises(Failure):
                    ci.guard(True)
                self.assertEqual(check.call_count, 4)
            for key, bad in [
                ('id -u', b'0'), ('am get-current-user', b'10'),
                ('getprop ro.build.version.sdk', b'35'), ('getprop ro.product.cpu.abi', b'arm64-v8a'),
                ('pm list packages -u', answers['pm list packages -u'] + b'package:app.velum'),
                ('pm list packages -3 -u', b'package:other'),
                ('settings get secure always_on_vpn_app', b'app.velum'),
                ('settings get secure always_on_vpn_lockdown', b'1'),
            ]:
                with self.subTest(key=key), patch.dict(answers, {key: bad}), self.assertRaises(Failure):
                    ci.guard()
            with patch.dict(ci.LAB, tunnels=lambda: [b'tun0']), self.assertRaises(Failure):
                ci.guard()
            adb.return_value += b'emulator-5562\tdevice\n'
            with self.assertRaises(Failure):
                ci.guard()

    def test_release_and_other_packages_cannot_reach_install(self):
        for manifest, debug in [(b'app.velum.MainActivity .VelumVpnService', False),
                                (b'app.other.MainActivity .VelumVpnService', True)]:
            apk = BytesIO()
            with zipfile.ZipFile(apk, 'w') as archive:
                archive.writestr('AndroidManifest.xml', manifest)
                for name in ('libvelum.so', 'libflutter.so'):
                    archive.writestr('lib/x86_64/' + name, b'fixture')
                if debug:
                    archive.writestr('assets/flutter_assets/kernel_blob.bin', b'fixture')
            with patch.dict(ci.LAB, adb=self.fail), self.assertRaisesRegex(Failure, 'debug APK'):
                ci.install(apk)

    def test_only_autoconnect_added_to_synthetic_profiles(self):
        expected = json.loads(ci.LAB['profiles'](None)[0])
        actual = json.loads(ci.fixture())
        self.assertIs(actual['settings'].pop('autoConnect'), True)
        self.assertEqual(actual, expected)
        self.assertEqual(actual['profiles'][actual['selected']]['name'], 'VelumLab')

    def test_never_replace_another_vpn_or_accept_wrong_action(self):
        initial, owner = (b'null', b'null'), (b'app.velum', b'0')
        for policy, action in [((b'other', b'0'), 'TURN ON'), (owner, 'REPLACE')]:
            taps = []
            with self.subTest(policy=policy, action=action), patch.object(ci, 'shell'), \
                    patch.object(ci, 'policy', side_effect=[initial, owner, policy]), \
                    patch.object(ci, 'system_ui', side_effect=['gear', 'always', 'block', {'text': action}]), \
                    patch.dict(ci.LAB, tap=taps.append), self.assertRaises(Failure):
                ci.enable_lockdown()
            self.assertEqual(taps, ['gear', 'always', 'block'])

    def test_no_radio_changes_without_hosted_isolation_and_empty_guest(self):
        with patch.object(ci, 'guard', side_effect=Failure('guard')), patch.object(ci, 'shell') as shell:
            with self.assertRaisesRegex(Failure, 'guard'):
                ci.prepare_uplinks()
            shell.assert_not_called()

    def test_both_networks_required_before_installing_and_guest_rechecked(self):
        modem = Mock(return_value=b'OK\r\n')
        both = {'WIFI': '1', 'MOBILE': '2'}
        uplinks = Mock(side_effect=[both, {'MOBILE': '2'}, {'WIFI': '1'}, both])
        with patch.object(ci, 'guard', return_value=both) as guard, \
                patch.object(ci, 'shell', return_value=b'1') as shell, \
                patch.object(ci, 'sim_ready', side_effect=[False, True]), patch.object(ci, 'verify_mobile') as probe, \
                patch.object(ci, 'radio_state', return_value='fixture'), \
                patch.dict(ci.LAB, adb=modem, uplinks=uplinks), \
                patch('time.sleep'):
            ci.prepare_uplinks()
        probe.assert_called_once()
        self.assertEqual(guard.call_count, 2)
        self.assertEqual(uplinks.call_count, 4)
        self.assertEqual(modem.call_args_list, [call('emu', 'gsm', 'voice', 'home'), call('emu', 'gsm', 'data', 'home')])
        self.assertEqual(shell.call_args_list, [call('settings put global mobile_data_always_on 1'),
                         call('settings get global mobile_data_always_on'), call('svc wifi disable'),
                         call('svc data enable'), call('svc wifi enable')])

    def test_unavailable_mobile_data_is_rearmed_once_only_on_an_empty_guest(self):
        mobile = {'MOBILE': '2'}
        both = {'WIFI': '1', **mobile}
        modem = Mock(return_value=b'OK')
        with patch.object(ci, 'guard', side_effect=[both, {}, both]) as guard, \
                patch.object(ci, 'sim_ready', return_value=True), patch.object(ci, 'verify_mobile') as probe, \
                patch.object(ci, 'shell', return_value=b'1') as shell, \
                patch.object(ci, 'radio_state', return_value='fixture'), \
                patch.dict(ci.LAB, adb=modem, uplinks=Mock(side_effect=[{}, mobile, both])), \
                patch('time.monotonic', side_effect=count(0, 61)):
            ci.prepare_uplinks()
        self.assertEqual(guard.call_count, 3)
        probe.assert_called_once()
        self.assertEqual(shell.call_args_list[-4:], [call('svc data enable'), call('svc data disable'),
                         call('svc data enable'), call('svc wifi enable')])
        self.assertEqual(modem.call_count, 4)

    def test_local_rechecks_before_retry_and_install(self):
        both = {'WIFI': '1', 'MOBILE': '2'}
        with patch.object(ci, 'guard', side_effect=[both, {}, Failure('occupied')]) as guard, \
                patch.object(ci, 'sim_ready', return_value=True), patch.object(ci, 'verify_mobile'), \
                patch.object(ci, 'shell', return_value=b'1'), patch.object(ci, 'radio_state'), \
                patch.dict(ci.LAB, adb=Mock(return_value=b'OK'), uplinks=Mock(side_effect=[{}, {'MOBILE': '2'}, both])), \
                patch('time.monotonic', side_effect=count(0, 61)), patch.object(ci, 'install', self.fail), \
                patch.object(ci, 'check_apk'), patch.object(Path, 'is_file', return_value=True), \
                patch.object(Path, 'is_symlink', return_value=False), self.assertRaisesRegex(Failure, 'occupied'):
            ci.run(Path('/lab/debug.apk'), True)
        self.assertEqual(guard.call_args_list, [call(True)] * 3)

    def test_mobile_only_timeout_restores_wifi_and_skips_install(self):
        with patch.object(ci, 'guard', return_value={}), patch.object(ci, 'shell', return_value=b'1') as shell, \
                patch.object(ci, 'sim_ready', return_value=True), \
                patch.object(ci, 'radio_state', return_value='fixture'), \
                patch.dict(ci.LAB, adb=Mock(return_value=b'OK'), uplinks=dict), \
                patch.object(ci, 'install', self.fail), patch('time.monotonic', side_effect=count(0, 61)), \
                self.assertRaisesRegex(Failure, 'mobile-only'):
            ci.run(None)
        self.assertEqual(shell.call_args_list.count(call('svc data disable')), 1)
        shell.assert_called_with('svc wifi enable')

    def test_registered_modem_can_restart_once_only_before_install(self):
        stalled = ci.EmptyModemStalled('mobile-only')
        for outcome in (None, stalled):
            with self.subTest(outcome=outcome), patch.object(ci, 'guard', return_value={}), \
                    patch.object(ci, 'prepare_empty_guest', side_effect=[stalled, outcome]) as prepare, \
                    patch.object(ci, 'reboot_empty_guest') as reboot, \
                    patch.object(ci, 'radio_state', return_value=self.registration):
                if outcome is None:
                    ci.prepare_uplinks(True)
                else:
                    with self.assertRaises(ci.EmptyModemStalled):
                        ci.prepare_uplinks(True)
                reboot.assert_called_once_with(True)
                self.assertEqual(prepare.call_args_list, [call(True), call(True)])

    def test_modem_restart_cannot_hide_traffic_failures_or_new_owners(self):
        timeout = ci.EmptyModemStalled('timeout')
        for reason, links, state in (
                (Failure('peer traffic'), {}, self.registration),
                (timeout, Failure('guest changed'), self.registration),
                (timeout, {'MOBILE': '2'}, self.registration),
                (timeout, {}, self.registration.replace('uninitialized', 'connected')),
                (timeout, {}, self.registration.replace('in-service', 'out-of-service')),
                (timeout, {}, 'dataState=uninitialized')):
            with self.subTest(state=state, links=links), \
                    patch.object(ci, 'guard', side_effect=[links]), \
                    patch.object(ci, 'prepare_empty_guest', side_effect=reason), \
                    patch.object(ci, 'radio_state', return_value=state), \
                    patch.object(ci, 'reboot_empty_guest', self.fail), self.assertRaises(Failure):
                ci.prepare_uplinks()

    def test_modem_reset_requires_a_new_boot_and_rechecks_empty_guest(self):
        old = b'11111111-2222-3333-4444-555555555555'
        new = b'11111111-2222-3333-4444-555555555556'
        sequence = [old, Failure('offline'), old, new, b'0', new, b'1', b'', b'']
        with patch.object(ci, 'guard', return_value={}) as guard, \
                patch.object(ci, 'shell', side_effect=sequence) as shell, \
                patch.dict(ci.LAB, adb=Mock()), patch('time.sleep'):
            ci.reboot_empty_guest(False)
            ci.LAB['adb'].assert_called_once_with('reboot')
            self.assertEqual(guard.call_args_list, [call(False), call(False)])
            self.assertEqual(shell.call_args_list[-2:],
                             [call('input keyevent KEYCODE_WAKEUP'), call('wm dismiss-keyguard')])
        with patch.object(ci, 'guard', return_value={}), \
                patch.object(ci, 'shell', return_value=old), \
                patch.dict(ci.LAB, adb=Mock()), patch('time.monotonic', side_effect=[0, 181]), \
                self.assertRaisesRegex(Failure, 'Missing distinct boot ID'):
            ci.reboot_empty_guest(False)

    def test_only_two_uninitialized_observations_classify_empty_modem_stall(self):
        for after in (self.registration, self.registration.replace('uninitialized', 'connecting')):
            with self.subTest(after=after), patch.object(ci, 'guard', return_value={}), \
                    patch.object(ci, 'radio_state', side_effect=[self.registration, after]), \
                    patch.object(ci, 'shell'), patch.object(ci, 'register_modem'), \
                    patch.dict(ci.LAB, uplinks=dict), patch('time.monotonic', side_effect=count(0, 61)), \
                    self.assertRaisesRegex(Failure, 'mobile-only') as failure:
                ci.wait_mobile()
            self.assertEqual(isinstance(failure.exception, ci.EmptyModemStalled), after == self.registration)

    def test_mobile_recovery_forbidden_after_guard_failure_or_wifi_disable_failure(self):
        for retry in (Failure('occupied'), {'WIFI': '1'}):
            with self.subTest(retry=retry), patch.object(ci, 'guard', side_effect=[{}, retry]), \
                    patch.object(ci, 'shell', return_value=b'1') as shell, \
                    patch.object(ci, 'sim_ready', return_value=True), \
                    patch.object(ci, 'radio_state', return_value='fixture'), \
                    patch.dict(ci.LAB, adb=Mock(return_value=b'OK'), uplinks=dict), \
                    patch.object(ci, 'install', self.fail), patch('time.monotonic', side_effect=count(0, 61)), \
                    self.assertRaises(Failure):
                ci.run(None)
            self.assertNotIn(call('svc data disable'), shell.call_args_list)
            shell.assert_called_with('svc wifi enable')

    def test_probe_needs_peer_reply_and_bidirectional_eth0_traffic(self):
        for reply, after, valid in [(b'\x05\x00', (102, 104), True), (b'\x05\xff', (102, 104), False),
                                    (b'\x05\x00', (100, 104), False), (b'\x05\x00', (102, 100), False)]:
            counters = Mock(side_effect=[{'eth0': (100, 100)}, {'eth0': after}])
            shell = Mock(return_value=reply + b'\nNC=0')
            with self.subTest(reply=reply, after=after), patch.dict(ci.LOCK['direct_tcp'].__globals__, shell=shell), \
                    patch.object(ci, 'guard', return_value={'MOBILE': '2'}), patch('time.sleep'), \
                    patch.dict(ci.LAB, counters=counters, uplinks=lambda: {'MOBILE': '2'}):
                if valid:
                    ci.verify_mobile('2')
                    shell.assert_called_once_with("toybox nc -w 3 10.0.2.2 19080 2>&1; printf '\\nNC=%s' \"$?\"",
                                                  data=b'\x05\x01\x00')
                else:
                    with self.assertRaises(Failure):
                        ci.verify_mobile('2')

    def test_first_mobile_sample_must_survive_empty_guest_recheck(self):
        old, new = {'MOBILE': '2'}, {'MOBILE': '3'}
        counters = Mock(side_effect=[{'eth0': (100, 100)}, {'eth0': (101, 101)}])
        probe = Mock(return_value=b'\x05\x00\nNC=0')
        with patch.object(ci, 'guard', side_effect=[{}, old, new, new]) as guard, patch('time.sleep'), \
                patch.dict(ci.LAB, counters=counters, uplinks=Mock(side_effect=[{}, old, new])), \
                patch.dict(ci.LOCK, direct_tcp=probe):
            ci.verify_mobile(ci.wait_mobile(True), True)
        self.assertEqual(guard.call_args_list, [call(True)] * 4)
        self.assertEqual(counters.call_count, 2)
        probe.assert_called_once()

    def test_disappearing_or_replaced_network_invalidates_successful_measurement(self):
        old, new = {'MOBILE': '2'}, {'MOBILE': '3'}
        for lost, last in (({}, (201, 201)), (new, (201, 201)), ({}, (201, 200))):
            checks = [old, new, new] if not lost else [old, new]
            counters = Mock(side_effect=[{'eth0': value} for value in
                                         [(100, 100), (101, 101), (200, 200), last]])
            probe = Mock(return_value=b'\x05\x00\nNC=0')
            with self.subTest(lost=lost, last=last), patch('time.sleep'), \
                    patch.object(ci, 'guard', side_effect=checks) as guard, \
                    patch.dict(ci.LAB, counters=counters, uplinks=Mock(side_effect=[lost, new])), \
                    patch.dict(ci.LOCK, direct_tcp=probe):
                if last == (201, 201):
                    ci.verify_mobile('2')
                else:
                    with self.assertRaisesRegex(Failure, 'bidirectional'):
                        ci.verify_mobile('2')
            self.assertEqual(guard.call_count, len(checks))
            self.assertEqual(probe.call_count, 2)
            self.assertEqual(counters.call_count, 4)

    def test_no_probe_on_unconfirmed_mobile_or_failed_recheck(self):
        for state in (Failure('adb offline'), ci.PEER['Failure']('isolation'), {'VPN': '7'}, {'WIFI': '1'}, {}):
            with self.subTest(state=state), patch('time.sleep'), \
                    patch.object(ci, 'guard', side_effect=[{}, state]), \
                    patch('time.monotonic', side_effect=[0, 0, 1, 2, 3, 30]), \
                    patch.dict(ci.LAB, counters=self.fail), patch.dict(ci.LOCK, direct_tcp=self.fail), \
                    self.assertRaises((Failure, ci.PEER['Failure'])) as failure:
                ci.verify_mobile('2')
            if isinstance(state, Exception):
                self.assertIs(failure.exception, state)
            elif state:
                self.assertIn('uplinks changed', str(failure.exception))
            else:
                self.assertIn('did not become ready', str(failure.exception))

    def test_delayed_route_rechecks_empty_guest_and_requires_fresh_traffic(self):
        mobile = {'MOBILE': '2'}
        for links, last in ((mobile, (102, 102)), ({}, (102, 102)), ({}, (102, 101))):
            counters = Mock(side_effect=[{'eth0': value} for value in
                                         [(100, 100), (101, 101), (101, 101), last]])
            probe = Mock(side_effect=[b'nc: connect: Network is unreachable\n\nNC=1', b'\x05\x00\nNC=0'])
            with self.subTest(links=links, last=last), patch.dict(ci.LOCK, direct_tcp=probe), patch('time.sleep'), \
                    patch.object(ci, 'guard', return_value=mobile) as guard, \
                    patch.dict(ci.LAB, counters=counters, uplinks=Mock(side_effect=[links, mobile])):
                if last == (102, 102):
                    ci.verify_mobile('2', True)
                else:
                    with self.assertRaisesRegex(Failure, 'bidirectional'):
                        ci.verify_mobile('2', True)
                self.assertEqual(guard.call_args_list, [call(True)] * (2 if links else 3))
                self.assertEqual(probe.call_count, 2)

    def test_probe_never_waits_through_adb_protocol_or_policy_errors(self):
        for result in (Failure('adb shell failed'), b'\x05\x00', b'\x05\x00\nNC=1', b'\x05\x00extra\nNC=0',
                       b'nc: connect: Permission denied\n\nNC=1', b'nc: connect: Connection refused\n\nNC=1',
                       b'private\nnc: connect: Network is unreachable\n\nNC=1'):
            probe = Mock(side_effect=[result])
            with self.subTest(result=result), patch.dict(ci.LOCK, direct_tcp=probe), \
                    patch.dict(ci.LAB, counters=lambda: {'eth0': (1, 1)}, uplinks=dict), \
                    patch.object(ci, 'guard', side_effect=[{'MOBILE': '2'}]), \
                    patch('time.sleep') as wait, patch('builtins.print') as output, \
                    self.assertRaises(Failure) as failure:
                ci.verify_mobile('2')
            wait.assert_called_once()
            probe.assert_called_once()
            self.assertNotIn('private', str(failure.exception) + str(output.mock_calls))

    def test_route_wait_bounded_and_stops_before_install_on_guest_change(self):
        mobile = {'MOBILE': '2'}
        for state in (Failure('occupied'), {'WIFI': '1', **mobile}, {}, mobile):
            probe = Mock(side_effect=[b'nc: connect: No route to host\n\nNC=1'])
            with self.subTest(state=state), patch.dict(ci.LOCK, direct_tcp=probe), \
                    patch.object(ci, 'guard', side_effect=[mobile, mobile, state]), patch('time.sleep'), \
                    patch('time.monotonic', side_effect=[0, 0, 0, 1, 1, 2, 31]), \
                    patch.object(ci, 'shell', return_value=b'1') as shell, patch.object(ci, 'radio_state'), \
                    patch.object(ci, 'sim_ready', return_value=True), patch.object(ci, 'register_modem'), \
                    patch.dict(ci.LAB, counters=lambda: {'eth0': (1, 1)}, uplinks=mobile.copy), \
                    patch.object(ci, 'install', self.fail), patch.object(ci, 'reboot_empty_guest', self.fail), \
                    self.assertRaises(Failure) as failure:
                ci.run(None)
            shell.assert_called_with('svc wifi enable')
            probe.assert_called_once()
            if state == mobile:
                self.assertIn('did not become ready', str(failure.exception))

    def test_mobile_loss_during_probe_or_final_guard_blocks_install(self):
        mobile = {'MOBILE': '2'}
        both = {'WIFI': '1', **mobile}
        for during_probe in (True, False):
            links = [mobile, {'WIFI': '1'}] if during_probe else [mobile, mobile, both]
            counters = Mock(side_effect=[{'eth0': (100, 100)}, {'eth0': (101, 101)}])
            with self.subTest(during_probe=during_probe), \
                    patch.object(ci, 'guard', side_effect=[both, mobile, {'WIFI': '1'}]), patch('time.sleep'), \
                    patch.object(ci, 'shell', side_effect=[b'', b'1', b'', b'', b'']) as shell, \
                    patch.dict(ci.LOCK, direct_tcp=lambda: b'\x05\x00\nNC=0'), \
                    patch.object(ci, 'sim_ready', return_value=True), patch.object(ci, 'radio_state'), \
                    patch.dict(ci.LAB, adb=Mock(return_value=b'OK'), uplinks=Mock(side_effect=links),
                               counters=counters), patch.object(ci, 'install', self.fail), self.assertRaises(Failure):
                ci.run(None)
            shell.assert_called_with('svc wifi enable')

    def test_missing_modem_or_foreign_vpn_cannot_reach_install(self):
        for links in ({'WIFI': '1'}, {'VPN': '7', 'WIFI': '1', 'MOBILE': '2'}):
            with patch.object(ci, 'guard', return_value=links), patch.object(ci, 'shell', return_value=b'1') as shell, \
                    patch.object(ci, 'sim_ready', return_value=True), patch.object(ci, 'radio_state'), \
                    patch.dict(ci.LAB, adb=Mock(return_value=b'OK'), uplinks=links.copy), patch.object(ci, 'install', self.fail), \
                    patch('time.monotonic', side_effect=count(0, 61)), self.assertRaises(Failure):
                ci.run(None)
            self.assertNotIn(call('svc data disable'), shell.call_args_list)

    def test_sim_timeout_does_not_change_radios_or_install(self):
        with patch.object(ci, 'guard'), patch.object(ci, 'radio_state', return_value='fixture'), \
                patch.object(ci, 'shell', return_value=b'NOT_READY') as shell, \
                patch.dict(ci.LAB, adb=self.fail), patch.object(ci, 'install', self.fail), \
                patch('time.monotonic', side_effect=count(0, 61)), self.assertRaisesRegex(Failure, 'SIM'):
            ci.run(None)
        shell.assert_called_once_with('getprop gsm.sim.state')

    def test_vpn_failure_does_not_retry_preparation(self):
        with patch.object(ci, 'prepare_uplinks') as prepare, patch.object(ci, 'install') as install, \
                patch.object(ci, 'consent', side_effect=Failure('VPN')), self.assertRaisesRegex(Failure, 'VPN'):
            ci.run(None)
        prepare.assert_called_once()
        install.assert_called_once()

    def test_guest_console_refusal_stops_before_install(self):
        with patch.object(ci, 'guard'), patch.object(ci, 'radio_state', return_value='fixture'), \
                patch.object(ci, 'sim_ready', return_value=True), \
                patch.dict(ci.LAB, adb=Mock(side_effect=[b'OK', b'KO'])), patch.object(ci, 'install', self.fail), \
                self.assertRaisesRegex(Failure, 'register data'):
            ci.run(None)

    def test_modem_observations_are_only_fixed_categories(self):
        registry = b'  mActiveDataSubId=76543\n    mIsDataEnabled=true\n    mDataConnectionState=1\n'
        for dump, result in [(registry, 'activeSubscription=yes dataEnabled=yes dataState=connecting'),
                             (b'mActiveDataSubId=-1\nmIsDataEnabled=false\nmDataConnectionState=0',
                              'activeSubscription=no dataEnabled=no dataState=disconnected'),
                             (b'mDataConnectionState=-1',
                              'activeSubscription=unknown dataEnabled=unknown dataState=uninitialized'),
                             (b'mIsDataEnabled=true',
                              'activeSubscription=unknown dataEnabled=yes dataState=missing'),
                             (b'mIsDataEnabled=private\nmDataConnectionState=secret',
                              'activeSubscription=unknown dataEnabled=unknown dataState=unknown')]:
            with patch.object(ci, 'shell', side_effect=[b'LOADED', b'HSPA', b'eth0: protected', dump, b'private']):
                self.assertEqual(ci.radio_state(), 'simReady=True hasRadio=True ethernet=True ' + result +
                                 ' packetRegistration=unknown')

    def test_packet_registration_is_independent_of_mobile_data_connection(self):
        for code, label in [(b'0', 'in-service'), (b'1', 'out-of-service'), (b'3', 'off'),
                            (b'0\nmDataRegState=1', 'unknown')]:
            with patch.object(ci, 'shell', side_effect=[b'READY', b'LTE', b'eth0:',
                         b'mDataConnectionState=-1', b'mDataRegState=' + code]):
                self.assertTrue(ci.radio_state().endswith(
                    'dataState=uninitialized packetRegistration=' + label))

    def test_transport_diagnostics_do_not_include_network_details(self):
        state = ci.LAB['uplink_state'](dict(VPN='7', WIFI='5', SSID='secret', under='[5]'))
        self.assertEqual(state, 'WIFI=True MOBILE=False VPN=True via=WIFI')

    def test_only_wifi_underlying_with_mobile_available(self):
        networks = dict(VPN='7', WIFI='5', MOBILE='6', under='[5]')
        ready = ci.LOCK['ready_networks']
        with patch.dict(ci.LAB, uplinks=networks.copy):
            self.assertTrue(ready())
            networks['under'] = '[6]'
            self.assertFalse(ready())
            networks['under'] = '[5]'
            del networks['MOBILE']
            self.assertFalse(ready())


if __name__ == '__main__':
    unittest.main()
