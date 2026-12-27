"""Offline XHTTP network transitions. No emulator, subprocess or socket."""
import importlib.util
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch


def script(name):
    spec = importlib.util.spec_from_file_location(name, Path(__file__).resolve().parents[1] / name)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


vpn = script('test-android-vpn.py')
fixture = script('test-android-xhttp.py')


class MobilityTest(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.folder = Path(tmp.name)
        self.witness = self.folder / 'fixture.sni'

    def test_requires_separate_xhttp_run(self):
        base = ['--disposable', '--apk', 'test.apk', '--xhttp-mobility']
        profile = ['--xhttp', 'fixture']
        with patch('sys.stderr'):
            for extra in ([], profile + ['--wifi-cycle'], profile + ['--cellular-cycle'], profile + ['--hy2']):
                with self.assertRaises(SystemExit):
                    vpn.parse_options(base + extra)
        self.assertTrue(vpn.parse_options(base + profile)[1].xhttp_mobility)

    def test_observer_records_only_expected_names_and_cleans_up(self):
        with patch.object(fixture.lab, 'check_isolation'), patch.object(fixture.lab, 'serve'), \
                patch.object(fixture.socketserver, 'ThreadingTCPServer'), patch.object(fixture.ssl, 'SSLContext') as tls:
            with fixture.observe_sni(self.folder, self.folder / 'fixture'):
                callback = tls.return_value.sni_callback
                callback(None, 'localhost', None)
                self.assertEqual(vpn.sni_count(self.witness), 1)
                callback(None, 'wrong.invalid', None)
                callback(None, None, None)
                self.assertEqual(self.witness.read_bytes(), b'+--')
                with self.assertRaises(vpn.Failure):
                    vpn.sni_count(self.witness)
            self.assertFalse(self.witness.exists())

    def simulate(self, fault=None):
        self.events = []
        # A server can probe its own REALITY target before any client exists.
        self.witness.write_bytes(b'++++++')
        wifi = dict(WIFI='1', MOBILE='2', VPN='3', under='[1]')
        mobile = dict(MOBILE='2', VPN='3', under='[2]')
        offline = dict(VPN='3', under='[]')
        recovered = dict(WIFI='4', VPN='3', under='[4]')
        links = wifi
        radio = b'HSPA'

        def shell(command):
            nonlocal links
            if command == 'getprop gsm.network.type':
                return radio
            if command == 'getprop gsm.sim.state':
                return b'READY'
            self.events.append(command)
            if command == 'svc wifi disable':
                links = mobile if 'MOBILE' in links else offline
            elif command == 'svc wifi enable':
                links = wifi if 'MOBILE' in links else recovered
            elif command == 'svc data disable':
                links = recovered
                # A hello before the actual outage cannot prove recovery.
                with self.witness.open('ab') as log:
                    log.write(b'+')
            elif command == 'svc data enable':
                links = wifi
            else:
                self.fail('unexpected shell command')

        def http(address, expected=None, *, xhttp, offline_tun=False):
            nonlocal radio, links
            self.assertTrue(xhttp)
            self.assertEqual(offline_tun, links == offline)
            self.events.append((links['under'], address))
            if links == offline:
                if fault == 'offline':
                    raise vpn.Failure('unexpected response')
                if fault == 'vpn':
                    links = dict(offline, VPN='9')
                return
            self.assertEqual(expected, b'test')
            if fault == 'startup-only':
                return
            if links == mobile and fault == 'radio':
                radio = b'LTE'
            if links == recovered and fault == 'stale':
                return
            with self.witness.open('ab') as log:
                log.write(b'-' if links == mobile and fault == 'name' else b'+')

        def counters():
            return dict.fromkeys(('tun0', 'wlan0', 'eth0'), (len(self.events), len(self.events)))

        with patch('subprocess.Popen', side_effect=AssertionError('offline only')), patch('builtins.print'), \
                patch.object(vpn, 'emulator'), patch.object(vpn, 'shell', shell), patch.object(vpn, 'http', http), \
                patch.object(vpn, 'uplinks', lambda: links), patch.object(vpn, 'tunnels', return_value=[b'tun0']), \
                patch.object(vpn, 'counters', counters), patch.object(vpn, 'expect_xhttp_active') as active:
            vpn.cellular_cycle(b'test', xhttp=(b'1', set()), witness=self.witness)
            self.assertEqual([x.kwargs['interface'] for x in active.call_args_list],
                             ['wlan0', 'eth0', 'wlan0', 'wlan0'])

    def test_hspa_and_outage(self):
        self.simulate()
        self.assertEqual([e for e in self.events if isinstance(e, tuple)],
                         [(link, address) for link in ('[1]', '[2]', '[1]', '[]', '[4]')
                          for address in (vpn.IPV4, vpn.IPV6)])

    def test_server_startup_cannot_prove_the_first_client_hello(self):
        with self.assertRaisesRegex(vpn.Failure, 'No fresh XHTTP ClientHello on WIFI'):
            self.simulate('startup-only')
        self.assertFalse(any(isinstance(e, str) for e in self.events))

    def test_failures_restore_guest_uplinks(self):
        for fault in ('name', 'radio', 'offline', 'vpn', 'stale'):
            with self.subTest(fault=fault):
                with self.assertRaises(vpn.Failure):
                    self.simulate(fault)
                controls = [e for e in self.events if isinstance(e, str)]
                if fault in ('name', 'radio'):
                    self.assertEqual(controls, ['svc wifi disable', 'svc wifi enable'])
                else:
                    self.assertEqual(controls[-2:], ['svc wifi enable', 'svc data enable'])


if __name__ == '__main__':
    unittest.main()
