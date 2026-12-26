"""Offline WireGuard handover tests. No emulator, subprocess or network."""
import importlib.util
from pathlib import Path
import unittest
from unittest.mock import Mock, patch

spec = importlib.util.spec_from_file_location(
    'wg', Path(__file__).resolve().parents[1] / 'test-android-wireguard.py')
wg = importlib.util.module_from_spec(spec)
spec.loader.exec_module(wg)
lab = wg.LAB['cellular_cycle'].__globals__
Failure = wg.LAB['Failure']


class HspaHandoverTest(unittest.TestCase):
    def simulate(self, fault=None):
        self.events = []
        wifi = dict(VPN='8', MOBILE='2', WIFI='1', under='[1]')
        mobile = dict(VPN='8', MOBILE='2', under='[2]')
        restored = dict(wifi, WIFI='3', under='[3]')
        links = wifi
        tun = b'tun0'
        radio = b'HSPA'
        counts = dict(http4=0, http6=0, udp4=0, udp6=0, dnsA=0, dnsAAAA=0, peerPid=33, rejected=0)

        def shell(command):
            nonlocal links
            if command == 'getprop gsm.network.type':
                return radio
            if command == 'getprop gsm.sim.state':
                return b'LOADED'
            self.events.append(command)
            if command == 'svc wifi disable':
                links = mobile
                if fault == 'peer':
                    counts['peerPid'] += 1
            elif command == 'svc wifi enable':
                links = restored
            else:
                self.fail('unexpected shell command')

        def guest(mode='', *, nonce=None):
            nonlocal links, tun, radio
            self.events.append((links['under'], mode or 'traffic'))
            if mode:
                return
            for key in ('http4', 'http6', 'udp4', 'udp6', 'dnsA', 'dnsAAAA'):
                if links != mobile or fault != key:
                    counts[key] += 1
            for key in ('http4Ids', 'http6Ids'):
                counts[key] = [nonce]
            if links == mobile:
                if fault == 'tun':
                    tun = b'tun1'
                if fault == 'radio':
                    radio = b'LTE'
                if fault == 'vpn':
                    links = dict(mobile, VPN='9')
                if fault == 'under':
                    links = dict(mobile, MOBILE='4', under='[4]')
                if fault == 'wifi':
                    links = dict(mobile, WIFI='3')

        def interfaces():
            return dict.fromkeys(('eth0', 'wlan0', 'tun0'), (counts['udp4'], counts['udp6']))

        with patch('subprocess.Popen', side_effect=AssertionError('offline only')), patch('builtins.print'), \
                patch.dict(lab, emulator=lambda: None, shell=shell, uplinks=lambda: links,
                           tunnels=lambda: [tun], counters=interfaces), \
                patch.dict(wg.LAB, uplinks=lambda: links), patch.object(wg, 'guard'), \
                patch.object(wg, 'witness', side_effect=guest), \
                patch.object(wg, 'counters', side_effect=lambda folder: counts.copy()):
            wg.hspa_handover(None)

    def test_both_probes_run_on_all_three_networks(self):
        self.simulate()
        self.assertEqual(self.events, [
            ('[1]', 'traffic'), ('[1]', 'system-dns'), 'svc wifi disable',
            ('[2]', 'traffic'), ('[2]', 'system-dns'), 'svc wifi enable',
            ('[3]', 'traffic'), ('[3]', 'system-dns')])

    def test_mobile_failure_restores_wifi_without_retry(self):
        for fault in ('tun', 'radio', 'vpn', 'under', 'wifi', 'peer', 'dnsA', 'dnsAAAA', 'http4', 'http6'):
            with self.subTest(fault=fault):
                with self.assertRaises(Failure):
                    self.simulate(fault)
                self.assertEqual(self.events[-1], 'svc wifi enable')
                self.assertEqual(self.events.count(('[2]', 'traffic')), 1)

    def test_preflight_rejects_missing_or_unsuitable_modem_before_staging(self):
        for values in ([b'ABSENT'], [b'READY', b''], [b'LOADED', b'LTE']):
            with self.subTest(values=values), patch.object(wg, 'guard'), \
                    patch.dict(lab, shell=Mock(side_effect=values)), \
                    patch.dict(wg.LOCK, both=self.fail), \
                    patch('sys.argv', ['wg', '--core', '.', '--ndk', '.', '--hspa-handover']), \
                    self.assertRaisesRegex(Failure, 'HSPA modem'):
                wg.main()


if __name__ == '__main__':
    unittest.main()
