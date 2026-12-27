#!/usr/bin/env python3
"""Offline Android XHTTP runner checks. No sockets, ADB or emulator."""
import importlib.util
import io
import json
from pathlib import Path
import tempfile
from types import SimpleNamespace
import unittest
import zipfile
from unittest.mock import ANY, call, patch


script = Path(__file__).resolve().parents[1] / 'test-android-vpn.py'
spec = importlib.util.spec_from_file_location('velum_android_vpn', script)
vpn = importlib.util.module_from_spec(spec)
spec.loader.exec_module(vpn)
spec = importlib.util.spec_from_file_location('velum_xhttp', script.with_name('test-android-xhttp.py'))
server = importlib.util.module_from_spec(spec)
spec.loader.exec_module(server)

URI = ('vless://00000000-0000-4000-8000-000000000001@10.0.2.2:19447?security=reality'
       '&type=xhttp&sni=localhost&mode=auto&fp=chrome&path=%2Fxhttp-test&sid=abcd&pbk=' + 'A' * 43)
NONCE = b'xhttp-only'
FLUTTER = {b'0100007F:CC01'}
BRIDGE = b'0100007F:C011'


class XHTTPRunnerTest(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.fixture = Path(tmp.name) / 'xhttp.json'
        self.write()

    def write(self, uri=URI, nonce=NONCE):
        self.fixture.write_text(json.dumps({'xhttp': uri, 'nonce': nonce.decode()}))

    def test_subscription_only_entrypoint_rejected_before_touching_emulator(self):
        apk = self.fixture.with_name('wrong.apk')
        with zipfile.ZipFile(apk, 'w') as archive:
            archive.writestr('AndroidManifest.xml', b'app.velum')
            archive.writestr('assets/flutter_assets/kernel_blob.bin',
                             b'test/velum-subscription-lab.pem')
        args = SimpleNamespace(apk=apk, xhttp=self.fixture, hy2=False, transports=None)
        with patch.object(vpn, 'isolation'), patch.object(vpn, 'emulator') as emulator, \
                patch.object(vpn, 'adb', side_effect=AssertionError('no ADB')):
            with self.assertRaisesRegex(vpn.Failure, 'subscription lab'):
                vpn.run(args)
            emulator.assert_not_called()

    def test_geo_metadata_can_only_reach_the_local_controls(self):
        config = server.server_config(URI, {}, 30501, dns_port=30502)
        deny, http, dns = config['outbounds']
        self.assertEqual(deny['protocol'], 'blackhole')
        self.assertEqual(http['settings']['redirect'], '127.0.0.1:30501')
        self.assertEqual(dns['settings'], {
            'redirect': '127.0.0.1:30502',
            'finalRules': [dict(action='allow', network='udp', ip=['127.0.0.1/32'], port='30502')]})
        ips, names, query = config['routing']['rules']
        self.assertEqual(ips['ip'], ['198.51.100.10/32', '2001:db8::10/128', '2.16.21.17/32'])
        self.assertEqual(names['domain'], ['full:store.epicgames.com', 'full:fakeepicgames.com'])
        self.assertEqual(query, dict(type='field', network='udp', port='53', ip=['192.0.2.53/32'],
                                     outboundTag='dns'))

    def test_server_only_forwards_lab_http_and_requires_isolation(self):
        config = server.server_config(URI, {}, 30501)
        inbound, = config['inbounds']
        self.assertEqual((inbound['listen'], inbound['port']), ('127.0.0.1', 19447))
        self.assertEqual(config['routing']['rules'], [
            dict(type='field', network='tcp', port='18080', outboundTag='origin',
                 ip=['198.51.100.10/32', '2001:db8::10/128'])])
        deny, origin = config['outbounds']
        self.assertEqual(deny['protocol'], 'blackhole')
        self.assertEqual(origin['settings'], {
            'redirect': '127.0.0.1:30501',
            'finalRules': [dict(action='allow', network='tcp', ip=['127.0.0.1/32'], port='30501')]})
        with patch.object(server.lab, 'check_isolation', side_effect=SystemExit), \
                patch.object(server.socket, 'socket') as listener, patch.object(server.subprocess, 'Popen') as child:
            with self.assertRaises(SystemExit), server.xray_engine('unused', self.fixture.parent, 'server', config):
                self.fail('Unisolated server started')
            child.assert_not_called()
            listener.assert_not_called()

    def test_separate_fixture_preserves_socks_and_rejection_controls(self):
        ordinary, _, _ = vpn.profiles(None)
        payload, nonce, lab = vpn.profiles(None, xhttp=self.fixture)
        self.assertEqual(nonce, NONCE)
        self.assertIsNone(lab)
        self.assertEqual(json.loads(payload)['profiles'], json.loads(ordinary)['profiles'] +
                         [{'name': 'VelumXHTTP', 'uri': URI}])
        with self.assertRaises(vpn.Failure):
            vpn.profiles(self.fixture, xhttp=self.fixture)
        with self.assertRaises(vpn.Failure):
            vpn.profiles(None, hy2=True, xhttp=self.fixture)

    def test_scroll_requires_the_named_transport_row_before_tapping(self):
        # The second row is fully visible on the 360 x 640 dp AVD. The
        # third may be clipped and the fourth absent from the UI hierarchy.
        anchor = {'bounds': '[0,816][720,976]', 'enabled': 'true'}
        for name in ('Vision', 'VelumXHTTP', 'VelumHY2'):
            with self.subTest(name=name), patch.object(
                    vpn, 'wait_ui', side_effect=['tab', anchor, vpn.Failure('missing')]) as ui, \
                    patch.object(vpn, 'tap') as tap, patch.object(vpn, 'shell') as shell:
                with self.assertRaisesRegex(vpn.Failure, 'missing'):
                    vpn.switch(name)
                shell.assert_called_once_with('input swipe 360 896 360 448 400')
                self.assertEqual(ui.call_args_list, [
                    call('Серверы', 'Отключить VPN', unique=True),
                    call('VelumBackup', 'Rejected', unique=True, on_missing=ANY),
                    call(name, 'VelumLab', unique=True),
                ])
                tap.assert_called_once_with('tab')

    def test_switch_taps_only_the_row_found_after_scroll(self):
        anchor = {'bounds': '[0,816][720,976]', 'enabled': 'true'}
        for name in ('Vision', 'VelumXHTTP', 'VelumHY2'):
            with self.subTest(name=name), patch.object(vpn, 'wait_ui', side_effect=['tab', anchor, name]), \
                    patch.object(vpn, 'tap') as tap, patch.object(vpn, 'shell') as shell:
                vpn.switch(name)
                shell.assert_called_once()
                self.assertEqual(tap.call_args_list, [call('tab'), call(name)])

    def test_reject_foreign_transport_invalid_reality_and_shared_response(self):
        for old, new in [('10.0.2.2', '127.0.0.1'), ('19447', '19444'), ('type=xhttp', 'type=tcp'),
                         ('reality', 'tls'), ('localhost', 'example.org'), ('auto', 'stream-up'),
                         ('mode=auto', 'mode=auto&mode=auto'), ('%2Fxhttp-test', '%2Fother'), ('chrome', 'other'),
                         ('abcd', 'abc'), ('pbk=', 'key=')]:
            with self.subTest(field=old), self.assertRaises(vpn.Failure):
                self.write(URI.replace(old, new))
                vpn.profiles(None, xhttp=self.fixture)
        self.write(nonce=vpn.NONCE)
        with self.assertRaises(vpn.Failure):
            vpn.profiles(None, xhttp=self.fixture)

    def test_only_velum_listeners_count(self):
        table = (b'sl local_address rem_address st tx_queue rx_queue tr tm->when retrnsmt uid\n'
                 b'0: 0100007F:C011 00000000:0000 0A 0:0 00:0 0 10123 0 42\n'
                 b'1: 0100007F:C012 00000000:0000 0A 0:0 00:0 0 10124 0 43\n'
                 b'2: 0100007F:C013 0100007F:C011 01 0:0 00:0 0 10123 0 44\n'
                 b'sl local_address remote_address st tx_queue rx_queue tr tm->when retrnsmt uid\n')
        with patch.object(vpn, 'shell', side_effect=[table, b'UNAVAILABLE']):
            self.assertEqual(vpn.app_tcp(b'10123'), ({BRIDGE}, 0))
            self.assertIsNone(vpn.app_tcp(b'10123'))

    def test_established_filters_uid_remote_address_port_and_state(self):
        table = (b'sl local_address rem_address st tx_queue rx_queue tr tm->when retrnsmt uid\n'
                 b'0: 0:C011 0202000A:4BF7 01 0:0 00:0 0 10123 0 42\n'
                 b'1: 0:C012 0202000A:4BF7 06 0:0 00:0 0 10123 0 43\n'
                 b'2: 0:C013 0202000A:4BF7 01 0:0 00:0 0 10124 0 44\n'
                 b'3: 0:C014 0202000A:4BF8 01 0:0 00:0 0 10123 0 45\n'
                 b'4: 0:C015 0302000A:4BF7 01 0:0 00:0 0 10123 0 46\n'
                 b'sl local_address remote_address st tx_queue rx_queue tr tm->when retrnsmt uid\n'
                 b'5: 0:C016 0000000000000000FFFF00000202000A:4BF7 01 0:0 00:0 0 10123 0 47\n')
        with patch.object(vpn, 'shell', return_value=table):
            self.assertEqual(vpn.app_tcp(b'10123'), (set(), 2))

    def test_handover_rejects_any_established_socket_on_previous_interface(self):
        addresses = b'    inet 10.0.2.16/24 brd 10.0.2.255 scope global wlan0\n'
        table = (b'sl local_address rem_address st tx_queue rx_queue tr tm->when retrnsmt uid\n'
                 b'0: 1002000A:C011 0202000A:4BF7 01 0:0 00:0 0 10123 0 42\n'
                 b'sl local_address remote_address st tx_queue rx_queue tr tm->when retrnsmt uid\n'
                 b'1: 0000000000000000FFFF00001002000A:C012 0000000000000000FFFF00000202000A:4BF7 '
                 b'01 0:0 00:0 0 10123 0 43\n')
        with patch.object(vpn, 'shell', side_effect=[addresses, table]):
            self.assertEqual(vpn.app_tcp(b'10123', interface='wlan0'), (set(), 2))
        for stale in (b'C011', b'C012'):
            old = table.replace(b'1002000A:' + stale, b'0F02000A:' + stale)
            with patch.object(vpn, 'shell', side_effect=[addresses, old]), \
                    self.assertRaisesRegex(vpn.Failure, 'unexpected uplink'):
                vpn.app_tcp(b'10123', interface='wlan0')

    def test_active_handover_needs_visible_listeners_and_connections(self):
        for snapshot in (None, (FLUTTER | {BRIDGE}, 0), (FLUTTER, 1)):
            with patch.object(vpn, 'app_tcp', return_value=snapshot), self.assertRaises(vpn.Failure):
                vpn.expect_xhttp_active(b'10123', FLUTTER, interface='eth0')
        with patch.object(vpn, 'shell', return_value=b'10123'), patch.object(vpn, 'tunnels', return_value=[b'tun0']), \
                patch.object(vpn, 'app_tcp', return_value=None), patch('builtins.print'), \
                self.assertRaisesRegex(vpn.Failure, 'readable Android TCP tables'):
            vpn.exercise_xhttp(NONCE, cellular=True)

    def test_established_leak_fails_before_and_after_switch(self):
        for baseline in (None, FLUTTER):
            with patch.object(vpn, 'app_tcp', return_value=(FLUTTER, 2)), \
                    patch.object(vpn.time, 'monotonic', side_effect=[0, 5]), \
                    self.assertRaisesRegex(vpn.Failure, '2 ESTABLISHED'):
                vpn.expect_xhttp_idle(b'10123', baseline)

    def test_idle_waits_for_shutdown_and_explicitly_skips_unreadable_tables(self):
        with patch.object(vpn, 'app_tcp', side_effect=[(FLUTTER, 2), (FLUTTER, 0), None]), \
                patch.object(vpn.time, 'sleep') as sleep, patch('builtins.print') as output:
            self.assertEqual(vpn.expect_xhttp_idle(b'10123', FLUTTER), FLUTTER)
            sleep.assert_called_once_with(.25)
            self.assertIsNone(vpn.expect_xhttp_idle(b'10123'))
            self.assertIn('SKIP XHTTP LISTEN and ESTABLISHED', output.call_args.args[0])

    def test_xhttp_round_trip_closes_each_bridge_even_with_port_reuse(self):
        for last in (BRIDGE, b'0100007F:C022'):
            with self.subTest(port=last), patch.object(vpn, 'shell', return_value=b'10123'), \
                    patch.object(vpn, 'tunnels', return_value=[b'tun0']), \
                    patch.object(vpn, 'app_tcp', side_effect=[
                        (FLUTTER, 0), (FLUTTER | {BRIDGE}, 1), (FLUTTER, 0),
                        (FLUTTER | {last}, 2), (FLUTTER, 0),
                    ]), patch.object(vpn, 'switch') as switch, patch.object(vpn, 'active'), \
                    patch.object(vpn, 'http') as http, patch('builtins.print'):
                uid, baseline = vpn.exercise_xhttp(NONCE)
                vpn.expect_xhttp_idle(uid, baseline)
                self.assertEqual(switch.call_args_list,
                                 [call('VelumXHTTP'), call('VelumBackup'), call('VelumXHTTP')])
                self.assertEqual(http.call_args_list, [
                    call(address, nonce) for nonce in (NONCE, vpn.NONCE, NONCE)
                    for address in (vpn.IPV4, vpn.IPV6)
                ])

    def test_tunnel_replacement_or_wildcard_listener_fails(self):
        for tunnel, reason in [(b'tun1', 'TUN changed'), (b'tun0', '127.0.0.1')]:
            with patch.object(vpn, 'shell', return_value=b'10123'), \
                    patch.object(vpn, 'tunnels', side_effect=[[b'tun0'], [tunnel]]), \
                    patch.object(vpn, 'app_tcp', side_effect=[(FLUTTER, 0), (FLUTTER | {b'00000000:CC02'}, 0)]), \
                    patch.object(vpn, 'switch'), patch.object(vpn, 'active'), patch.object(vpn, 'http'), patch('builtins.print'), \
                    self.assertRaisesRegex(vpn.Failure, reason):
                vpn.exercise_xhttp(NONCE)

    def test_bridge_leak_or_loss_of_visibility_fails(self):
        for table in ((FLUTTER | {BRIDGE}, 0), None):
            with patch.object(vpn, 'app_tcp', return_value=table), \
                    patch.object(vpn.time, 'monotonic', side_effect=[0, 10]), self.assertRaises(vpn.Failure):
                vpn.expect_xhttp_idle(b'10123', FLUTTER)

    def test_cellular_cycle_runs_inside_xhttp_with_no_socks_fallback(self):
        state = {'profile': 'VelumLab', 'network': 'WIFI'}
        probes = []

        def switch(name):
            if name != 'Rejected':
                state['profile'] = name

        def shell(command):
            if command == 'getprop ro.build.version.sdk':
                return b'32'
            if command == 'run-as app.velum id -u':
                return b'10123'
            self.assertEqual(state['profile'], 'VelumXHTTP')
            state['network'] = {'svc wifi disable': 'MOBILE', 'svc wifi enable': 'WIFI'}[command]

        def links():
            return (dict(WIFI='1', MOBILE='2', VPN='3', under='[1]') if state['network'] == 'WIFI'
                    else dict(MOBILE='2', VPN='3', under='[2]'))

        def tcp(uid, *, interface=None):
            if state['profile'] == 'VelumXHTTP':
                if interface:
                    self.assertEqual(interface, 'wlan0' if state['network'] == 'WIFI' else 'eth0')
                return FLUTTER | {BRIDGE}, 1
            return FLUTTER, 0

        def http(address, expected=vpn.NONCE, *, xhttp=False):
            if xhttp:
                probes.append((state['profile'], state['network'], address, expected))

        def counters():
            return dict.fromkeys(('tun0', 'wlan0', 'eth0'), (len(probes), len(probes)))

        def ui(*labels, **kwargs):
            if 'VPN выключен' in labels:
                state['profile'] = None

        with patch.object(vpn, 'wait_ui', ui), patch.object(vpn, 'tap'), patch.object(vpn, 'switch', switch), \
                patch.object(vpn, 'active'), patch.object(vpn, 'shell', shell), patch.object(vpn, 'emulator'), \
                patch.object(vpn, 'app_tcp', tcp), patch.object(vpn, 'http', http), patch.object(vpn, 'counters', counters), \
                patch.object(vpn, 'uplinks', links), patch.object(vpn, 'expect_tunnels'), \
                patch.object(vpn, 'tunnels', return_value=[b'tun0']), patch.object(vpn.time, 'sleep'), patch('builtins.print'):
            vpn.exercise(False, NONCE, False, True, None, xhttp=True)
        self.assertEqual(probes, [('VelumXHTTP', network, address, NONCE)
                                  for network in ('WIFI', 'MOBILE', 'WIFI')
                                  for address in (vpn.IPV4, vpn.IPV6)])

    def test_mobile_failure_restores_wifi_without_retrying_or_passing(self):
        wifi = dict(WIFI='1', MOBILE='2', VPN='3', under='[1]')
        mobile = dict(MOBILE='2', VPN='3', under='[2]')
        for failure in ('first request', 'VPN changed', 'wrong uplink', 'TUN lost', 'no RX', 'no TX'):
            last = dict(mobile)
            if failure == 'VPN changed':
                last['VPN'] = '9'
            if failure == 'wrong uplink':
                last.update(wifi)
            before = dict.fromkeys(('tun0', 'wlan0', 'eth0'), (10, 10))
            after = dict.fromkeys(before, (20, 20))
            end = dict(after)
            if failure == 'no RX':
                end['eth0'] = (10, 20)
            if failure == 'no TX':
                end['tun0'] = (20, 10)
            calls = [None, None, vpn.Failure('first request')] if failure == 'first request' else None
            with self.subTest(failure=failure), patch.object(vpn, 'shell') as shell, patch.object(vpn, 'emulator'), \
                    patch.object(vpn, 'uplinks', side_effect=[wifi, wifi, wifi, mobile, last]), \
                    patch.object(vpn, 'tunnels', side_effect=[[b'tun0']] * 4 + [[b'tun1' if failure == 'TUN lost' else b'tun0']]), \
                    patch.object(vpn, 'expect_tunnels'), patch.object(vpn, 'expect_xhttp_active'), \
                    patch.object(vpn, 'http', side_effect=calls) as http, patch('builtins.print') as output, \
                    patch.object(vpn, 'counters', side_effect=[before, after, before, end]):
                with self.assertRaises(vpn.Failure):
                    vpn.cellular_cycle(NONCE, xhttp=(b'10123', FLUTTER))
                self.assertEqual(shell.call_args_list, [call('svc wifi disable'), call('svc wifi enable')])
                self.assertEqual(http.call_count, 3 if calls else 4)
                self.assertNotIn('MOBILE', str(output.call_args_list))

    def test_non_xhttp_cycles_keep_original_traffic_and_observation_requirements(self):
        wifi = dict(WIFI='1', MOBILE='2', VPN='3', under='[1]')
        mobile = dict(MOBILE='2', VPN='3', under='[2]')
        counters = [dict.fromkeys(('tun0', 'wlan0', 'eth0'), (i, i)) for i in range(6)]
        for custom in (False, True):
            with patch.object(vpn, 'shell'), patch.object(vpn, 'emulator'), patch.object(vpn, 'expect_tunnels'), \
                    patch.object(vpn, 'tunnels', return_value=[b'tun0']), patch.object(vpn, 'app_tcp') as tcp, \
                    patch.object(vpn, 'uplinks', side_effect=[wifi, wifi, mobile, wifi]), \
                    patch.object(vpn, 'counters', side_effect=counters), patch.object(vpn, 'http') as http, \
                    patch('builtins.print'):
                vpn.cellular_cycle(vpn.NONCE, traffic=http if custom else None)
                self.assertEqual(http.call_args_list, [call()] * 3 if custom else
                                 [call(vpn.IPV4, vpn.NONCE), call(vpn.IPV6, vpn.NONCE)] * 3)
                tcp.assert_not_called()

    @staticmethod
    def origin_response(path):
        handler = server.Origin.__new__(server.Origin)
        handler.command, handler.request_version = 'GET', 'HTTP/1.1'
        handler.server = SimpleNamespace(nonce=NONCE, transport='xhttp')
        handler.path = path
        handler.requestline = f'GET {path} HTTP/1.1'
        handler.wfile = io.BytesIO()
        handler.do_GET()
        return handler.wfile.getvalue() + b'\nNC=0'

    def test_return_to_wifi_rejects_replayed_ipv6_and_stalled_counters(self):
        wifi = dict(WIFI='1', MOBILE='2', VPN='3', under='[1]')
        mobile = dict(MOBILE='2', VPN='3', under='[2]')
        restored = dict(wifi, WIFI='4', under='[4]')
        challenges = [f'{index:032x}' for index in range(6)]
        for fault in ('replay', 'wlan0', 'tun0'):
            counters = [dict.fromkeys(('tun0', 'wlan0', 'eth0'), (i, i)) for i in range(6)]
            if fault != 'replay':
                counters[-1][fault] = (4, 5) if fault == 'wlan0' else (5, 4)
            expected = 'Missing fresh XHTTP response' if fault == 'replay' else 'No bidirectional traffic on ' + fault
            with self.subTest(fault=fault), patch.object(vpn, 'shell'), patch.object(vpn, 'emulator'), \
                    patch.object(vpn, 'uplinks', side_effect=[wifi, wifi, wifi, mobile, mobile, restored, restored]), \
                    patch.object(vpn, 'tunnels', return_value=[b'tun0']), patch.object(vpn, 'expect_xhttp_active'), \
                    patch.object(vpn, 'counters', side_effect=counters), patch('builtins.print') as output, \
                    patch.object(vpn.secrets, 'token_hex', side_effect=challenges), \
                    patch.object(vpn.subprocess, 'Popen') as process:
                child = process.return_value.__enter__.return_value
                child.wait.return_value = 0
                replies = challenges.copy()
                if fault == 'replay':
                    replies[-1] = challenges[1]  # IPv6 response from the original Wi-Fi network.
                child.stdout.read.side_effect = [self.origin_response('/probe/' + key) for key in replies]
                with self.assertRaisesRegex(vpn.Failure, expected):
                    vpn.cellular_cycle(NONCE, xhttp=(b'10123', FLUTTER))
                self.assertEqual(process.call_count, 6)
                self.assertNotIn(call('PASS active uplink', 'WIFI', '4', flush=True), output.call_args_list)

    def test_each_probe_requires_its_own_origin_response(self):
        challenge = 'ab' * 16
        for path, nonce, status in [('/probe/' + challenge, NONCE, 0), ('/probe/' + 'cd' * 16, NONCE, 0),
                                     ('/', NONCE, 0), ('/probe/' + challenge, vpn.NONCE, 0),
                                     ('/probe/' + challenge, NONCE, 1)]:
            with self.subTest(path=path, status=status), patch('builtins.print'), \
                    patch.object(vpn.secrets, 'token_hex', return_value=challenge), \
                    patch.object(vpn.subprocess, 'Popen') as process:
                child = process.return_value.__enter__.return_value
                child.stdout = io.BytesIO(self.origin_response(path))
                child.stdin = io.BytesIO()
                child.wait.return_value = status
                if path == '/probe/' + challenge and nonce == NONCE and status == 0:
                    vpn.http(vpn.IPV4, nonce, xhttp=True)
                    self.assertTrue(child.stdin.getvalue().startswith(b'GET ' + path.encode() + b' HTTP/1.1\r\n'))
                else:
                    with self.assertRaises(vpn.Failure):
                        vpn.http(vpn.IPV4, nonce, xhttp=True)


if __name__ == '__main__':
    unittest.main()
