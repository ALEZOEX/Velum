"""Offline checks for the disposable Android soak. No ADB or sockets."""
from contextlib import redirect_stdout
import importlib.util
import io
import json
from pathlib import Path
import unittest
from unittest.mock import Mock, call, patch

spec = importlib.util.spec_from_file_location(
    'soak', Path(__file__).resolve().parents[1] / 'test-android-soak.py')
soak = importlib.util.module_from_spec(spec)
spec.loader.exec_module(soak)


def proc_stat(user=10, system=3, start=900):
    return (f'123 (app ) velum) S 1 2 3 4 5 6 7 8 9 10 {user} {system} '
            f'100 200 20 0 8 0 {start} 1234 5678\n').encode()


class AndroidSoakTest(unittest.TestCase):
    def setUp(self):
        self.session = dict(uri='socks5://10.0.2.2:19080#VelumLab', exclusions=[],
                            settings=dict(mode='tun', ipv6=True, dns='udp://192.0.2.53:53', rules=[]))
        self.data = {
            'getprop sys.boot_completed': b'1',
            'getprop ro.product.cpu.abi': b'x86_64',
            'getprop ro.build.version.sdk': b'34',
            'getprop ro.kernel.qemu': b'1',
            'getprop ro.boot.qemu.avd_name': b'VelumLab',
            'id -u': b'2000',
            'am get-current-user': b'0',
            'settings get secure always_on_vpn_app': b'app.velum',
            'settings get secure always_on_vpn_lockdown': b'1',
            'pm list packages -3 -u': b'package:app.velum',
            'pm list packages -u': b'package:android\npackage:app.velum',
            'pidof app.velum': b'123',
            'run-as app.velum ls -1 /proc/123/fd': b'0\n1\n3\n',
            'dumpsys meminfo -s 123': b'** MEMINFO in pid 123 [app.velum] **\n TOTAL PSS: 500 TOTAL RSS: 900',
            'ping': b'PING velum.test (198.51.100.10) 56(84) bytes of data.',
            'ping6': b'PING velum.test(2001:db8::10) 56 data bytes',
        }
        self.stat = Mock(return_value=proc_stat())
        self.isolation = Mock()
        self.adb = Mock(return_value=b'List of devices attached\nemulator-5560\tdevice\n')
        self.http = Mock()
        self.counters = Mock(side_effect=[{'tun0': (n, 2*n)} for n in range(4)])
        self.links = Mock(return_value={'VPN': '105'})
        self.now = 0

        def shell(command):
            if command == 'run-as app.velum cat /proc/123/stat 2>/dev/null || true':
                return self.stat()
            if command == 'run-as app.velum cat no_backup/vpn-session.json':
                return json.dumps(self.session).encode()
            if command.startswith(('ping ', 'ping6 ')) and 'velum.test' in command:
                return self.data[command.split()[0]]
            return self.data[command]

        for p in (patch('subprocess.Popen', side_effect=AssertionError('Offline only')),
                  patch.dict(soak.PEER, isolation=self.isolation),
                  patch.dict(soak.LAB, isolation=Mock(), adb=self.adb, http=self.http,
                             counters=self.counters, uplinks=self.links),
                  patch.dict(soak.LAB['emulator'].__globals__, shell=shell),
                  patch.dict(soak.LOCK['ready'].__globals__, shell=shell),
                  patch.object(soak, 'shell', shell),
                  patch.object(soak.time, 'monotonic', lambda: self.now),
                  patch.object(soak.time, 'sleep', self.pause)):
            p.start()
            self.addCleanup(p.stop)

    def pause(self, seconds):
        self.now += seconds

    def execute(self, *args, status=1):
        output = io.StringIO()
        with redirect_stdout(output):
            code = soak.main(['--disposable', '--seconds', '20', '--interval', '20', *args])
        self.assertNotIn('secret', output.getvalue())
        report = json.loads(output.getvalue())
        self.assertEqual(code, status, report)
        self.assertEqual(report['ok'], status == 0)
        return report

    def test_rounds(self):
        report = self.execute(status=0)
        self.assertEqual(self.http.call_args_list, [call('198.51.100.10'), call('2001:db8::10')] * 2)
        self.assertEqual(report['rounds'], 2)
        self.assertEqual(report['elapsed_seconds'], 20)
        self.assertEqual(report['cpu_ticks']['last_delta'], 0)
        self.assertEqual(report['fds']['last'], 3)
        self.assertEqual(report['pss_kib']['peak'], 500)
        self.assertEqual(report['rss_kib']['growth'], 0)
        self.assertEqual((report['tun_rx_bytes'], report['tun_tx_bytes']), (3, 6))

    def test_cpu_from_first_completed_round(self):
        self.counters.side_effect = [{'tun0': (n, 2*n)} for n in range(6)]
        self.stat.side_effect = [proc_stat(), proc_stat(20, 7), proc_stat(24, 8),
                                 proc_stat(26, 10), proc_stat(27, 11), proc_stat(29, 12)]
        report = self.execute('--interval', '10', status=0)
        self.assertEqual(report['cpu_ticks'], dict(initial=27, last=41, growth=14, last_delta=5))

    def test_missing_cpu_is_not_zero(self):
        for raw in (b'', b'secret', proc_stat(user='secret'), proc_stat(start=0),
                    proc_stat().replace(b'123 (', b'456 (')):
            with self.subTest(raw=raw):
                self.counters.side_effect = [{'tun0': (n, 2*n)} for n in range(4)]
                self.stat.side_effect = [proc_stat(), proc_stat(), raw, proc_stat()]
                self.assertIsNone(self.execute(status=0)['cpu_ticks'])

    def test_missing_cpu_keeps_resource_checks(self):
        self.stat.return_value = b''
        self.data['dumpsys meminfo -s 123'] = b'secret'
        self.assertEqual(self.execute()['stage'], 'resources')

    def test_cpu_transport_failure_is_fatal(self):
        self.stat.side_effect = soak.LAB['Failure']('secret')
        self.assertEqual(self.execute()['stage'], 'baseline')
        self.http.assert_not_called()

    def test_reused_pid_or_counter_reset(self):
        for replacement in (proc_stat(100, 50, start=901), proc_stat(1, 1)):
            with self.subTest(replacement=replacement):
                self.counters.side_effect = [{'tun0': (n, 2*n)} for n in range(4)]
                self.stat.side_effect = [proc_stat(), proc_stat(), replacement]
                report = self.execute()
                self.assertEqual(report['stage'], 'continuity')
                self.assertEqual(report['rounds'], 1)

    def test_pid_reuse_during_first_round(self):
        self.stat.side_effect = [proc_stat(), proc_stat(start=901)]
        report = self.execute()
        self.assertEqual(report['stage'], 'continuity')
        self.assertEqual(report['rounds'], 0)

    def test_pid_reuse_after_missing_sample(self):
        self.stat.side_effect = [proc_stat(), b'', proc_stat(start=901)]
        self.assertEqual(self.execute()['stage'], 'continuity')
        self.assertEqual(self.http.call_count, 2)

    def test_isolation_precedes_adb(self):
        self.isolation.side_effect = RuntimeError('secret')
        self.assertEqual(self.execute()['stage'], 'guard')
        self.adb.assert_not_called()
        self.http.assert_not_called()

    def test_refuse_guest(self):
        for key in ('getprop ro.product.cpu.abi', 'getprop ro.build.version.sdk', 'am get-current-user',
                    'settings get secure always_on_vpn_app', 'settings get secure always_on_vpn_lockdown',
                    'getprop ro.boot.qemu.avd_name', 'pm list packages -3 -u'):
            with self.subTest(key=key), patch.dict(self.data, {key: b'secret'}):
                self.assertEqual(self.execute()['stage'], 'guard')
        self.session['uri'] = 'secret'
        self.assertEqual(self.execute()['stage'], 'guard')
        self.http.assert_not_called()

    def test_policy_lost_in_pause(self):
        def change(seconds):
            self.pause(seconds)
            self.data['settings get secure always_on_vpn_lockdown'] = b'0'
        with patch.object(soak.time, 'sleep', change):
            self.assertEqual(self.execute()['rounds'], 1)
        self.assertEqual(self.http.call_count, 2)

    def test_replaced_process(self):
        self.http.side_effect = lambda _: self.data.update({'pidof app.velum': b'999'})
        self.assertEqual(self.execute()['stage'], 'continuity')

    def test_replaced_vpn_with_same_tun(self):
        self.links.side_effect = [{'VPN': '105'}, {'VPN': '106'}]
        self.assertEqual(self.execute()['stage'], 'continuity')

    def test_tun_ambiguous_stalled_or_reset(self):
        for current in ({}, {'tun1': (4, 4)}, {'tun0': (4, 4), 'tun1': (4, 4)},
                        {'tun0': (2, 4)}, {'tun0': (3, 0)}):
            with self.subTest(current=current):
                self.counters.side_effect = [{'tun0': (2, 2)}, current]
                self.assertEqual(self.execute()['stage'], 'continuity')

    def test_missing_memory_or_fds(self):
        for key in ('dumpsys meminfo -s 123', 'run-as app.velum ls -1 /proc/123/fd'):
            with patch.dict(self.data, {key: b'secret'}):
                self.assertEqual(self.execute()['stage'], 'resources')

    def test_growth(self):
        def change(seconds):
            self.pause(seconds)
            self.data['run-as app.velum ls -1 /proc/123/fd'] += b'4\n'
        with patch.object(soak.time, 'sleep', change):
            report = self.execute('--max-growth-fds', '0')
        self.assertEqual(report['stage'], 'fds_limit')
        self.assertEqual(report['fds']['growth'], 1)

    def test_wrong_address(self):
        for key, stage in [('ping', 'dns_a'), ('ping6', 'dns_aaaa')]:
            with patch.dict(self.data, {key: b'PING velum.test (198.51.100.100) secret'}):
                self.assertEqual(self.execute()['stage'], stage)

    def test_reset_between_rounds(self):
        self.counters.side_effect = [{'tun0': counts} for counts in [(1, 1), (12, 8), (9, 8)]]
        report = self.execute()
        self.assertEqual(report['stage'], 'continuity')
        self.assertEqual(report['rounds'], 1)
        self.assertEqual(self.http.call_count, 2)

    def test_interrupt(self):
        self.http.side_effect = KeyboardInterrupt
        self.assertTrue(self.execute(status=130)['interrupted'])

    def test_http_failure_redacted(self):
        def failure(address):
            print('secret')
            raise RuntimeError('secret')
        self.http.side_effect = failure
        self.assertEqual(self.execute()['stage'], 'http4')


if __name__ == '__main__':
    unittest.main()
