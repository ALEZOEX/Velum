"""Offline guard and UI checks for the hosted AOSP fixture. No ADB."""
import importlib.util
from io import BytesIO
import json
import os
from pathlib import Path
import unittest
from unittest.mock import Mock, call, patch
import zipfile


spec = importlib.util.spec_from_file_location(
    'prepare', Path(__file__).resolve().parents[1] / 'test-android-prepare-ci.py')
ci = importlib.util.module_from_spec(spec)
spec.loader.exec_module(ci)
Failure = ci.LAB['Failure']


class PrepareTests(unittest.TestCase):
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

    def test_no_adb_before_strict_namespace_guard(self):
        with patch.dict(os.environ, ci.HOSTED, clear=True), patch.dict(ci.LAB, adb=self.fail), \
                patch.dict(ci.PEER, isolation=Mock(side_effect=ci.PEER['Failure']('isolation'))), \
                self.assertRaisesRegex(ci.PEER['Failure'], 'isolation'):
            ci.guard()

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
        with patch.object(ci, 'guard') as guard, patch.object(ci, 'shell', return_value=b'1') as shell, \
                patch.object(ci, 'radio_state', return_value='fixture'), \
                patch.dict(ci.LAB, adb=modem, uplinks=uplinks), \
                patch('time.sleep'):
            ci.prepare_uplinks()
        self.assertEqual(guard.call_count, 2)
        self.assertEqual(uplinks.call_count, 4)
        self.assertEqual(modem.call_args_list, [call('emu', 'gsm', 'voice', 'home'), call('emu', 'gsm', 'data', 'home')])
        self.assertEqual(shell.call_args_list, [call('settings put global mobile_data_always_on 1'),
                         call('settings get global mobile_data_always_on'), call('svc wifi disable'),
                         call('svc data enable'), call('svc wifi enable')])

    def test_mobile_only_timeout_restores_wifi_and_skips_install(self):
        with patch.object(ci, 'guard'), patch.object(ci, 'shell', return_value=b'1') as shell, \
                patch.object(ci, 'radio_state', return_value='fixture'), \
                patch.dict(ci.LAB, adb=Mock(return_value=b'OK'), uplinks=dict), \
                patch.object(ci, 'install', self.fail), patch('time.monotonic', side_effect=[0, 61]), \
                self.assertRaisesRegex(Failure, 'mobile-only'):
            ci.run(None)
        shell.assert_called_with('svc wifi enable')

    def test_missing_modem_or_foreign_vpn_cannot_reach_install(self):
        for links in ({'WIFI': '1'}, {'VPN': '7', 'WIFI': '1', 'MOBILE': '2'}):
            with patch.object(ci, 'guard'), patch.object(ci, 'shell', return_value=b'1'), \
                    patch.dict(ci.LAB, adb=Mock(return_value=b'OK'), uplinks=links.copy), patch.object(ci, 'install', self.fail), \
                    patch('time.monotonic', side_effect=[0, 61]), self.assertRaises(Failure):
                ci.run(None)

    def test_guest_console_refusal_stops_before_install(self):
        with patch.object(ci, 'guard'), patch.object(ci, 'radio_state', return_value='fixture'), \
                patch.dict(ci.LAB, adb=Mock(side_effect=[b'OK', b'KO'])), patch.object(ci, 'install', self.fail), \
                self.assertRaisesRegex(Failure, 'register data'):
            ci.run(None)

    def test_modem_observations_are_only_flags(self):
        with patch.object(ci, 'shell', side_effect=[b'LOADED', b'HSPA', b'eth0: protected']):
            self.assertEqual(ci.radio_state(), 'simReady=True hasRadio=True ethernet=True')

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
