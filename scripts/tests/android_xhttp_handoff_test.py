"""Offline checks for signed XHTTP mobility. No guest or network access."""
import importlib.util
from pathlib import Path
import tempfile
from types import SimpleNamespace
import unittest
from unittest.mock import Mock, patch


spec = importlib.util.spec_from_file_location(
    'signed_handoff', Path(__file__).resolve().parents[1] / 'test-android-signed-xhttp.py')
runner = importlib.util.module_from_spec(spec)
spec.loader.exec_module(runner)
LAB, VPN = runner.LAB, runner.VPN


class HandoffTest(unittest.TestCase):
    def setUp(self):
        for target in ('subprocess.Popen', 'socket.socket'):
            self.enterContext(patch(target, side_effect=AssertionError('Offline only')))
        self.enterContext(patch('builtins.print'))
        path = Path(self.enterContext(tempfile.TemporaryDirectory())) / 'peer'
        self.sni = path.with_suffix('.sni')
        self.sni.write_bytes(b'+++')
        self.trace = path.with_suffix('.routes')
        self.trace.touch()
        self.scenario = runner.Handoff(path, b'fresh')
        self.wifi = self.mobile = True
        self.network = '101'
        self.commands = []
        self.probes = []
        self.active = Mock()
        self.enterContext(patch.dict(LAB, shell=self.shell, emulator=Mock(), require_hspa=Mock(),
                                     expect_xhttp_idle=Mock(return_value=set()), expect_xhttp_active=self.active,
                                     tap=Mock(side_effect=self.reconnect), wait_ui=Mock(), expect_tunnels=Mock(),
                                     uplinks=self.links, tunnels=lambda: [b'tun0'], active=Mock(), http=self.http,
                                     counters=self.counters))
        self.enterContext(patch.dict(VPN, exercise=lambda before, cycle, **_: cycle(before)))
        self.enterContext(patch.dict(VPN['UPGRADE'], guard=Mock()))
        self.enterContext(patch.dict(VPN['ROUTES'], exchange=self.exchange))

    def shell(self, command):
        if command == 'pm list packages -U app.velum':
            return b'package:app.velum uid:10123\n'
        if command == 'pidof app.velum':
            return b'457\n'
        self.commands.append(command)
        service, kind, value = command.split()
        self.assertEqual(service, 'svc')
        self.assertIn(value, ('enable', 'disable'))
        setattr(self, {'data': 'mobile', 'wifi': 'wifi'}[kind], value == 'enable')

    def links(self):
        result = dict(VPN=self.network, under='[]')
        if self.mobile:
            result.update(MOBILE='10', under='[10]')
        if self.wifi:
            result.update(WIFI='11', under='[11]')
        return result

    def reconnect(self, _):
        self.network = '102'

    def counters(self):
        count = self.trace.stat().st_size
        return dict.fromkeys(('tun0', 'wlan0', 'eth0'), (count, count))

    def http(self, address, nonce=None, *, xhttp, offline_tun=False):
        self.assertTrue(xhttp)
        self.probes.append((address, offline_tun))
        if offline_tun:
            self.assertFalse(self.wifi or self.mobile)
            return
        self.assertEqual(nonce, b'fresh')
        self.sni.write_bytes(self.sni.read_bytes() + b'+')
        self.trace.write_bytes(self.trace.read_bytes() + b'H')

    def exchange(self, protocol, address, port, query):
        self.assertEqual((protocol, address, port), ('UDP', '172.28.0.2', 53))
        (kind, name), reply = VPN['PEER']['dns_reply'](query)
        self.assertEqual(name, 'other.test')
        self.trace.write_bytes(self.trace.read_bytes() + {'A': b'4', 'AAAA': b'6'}[kind])
        return b'DATA\n' + reply

    def test_incomplete_arguments_refused_before_guest_access(self):
        for handoff, ndk in ((True, None), (False, Path('ndk'))):
            with self.subTest(handoff=handoff), self.assertRaisesRegex(LAB['Failure'], 'together'):
                runner.run(SimpleNamespace(disposable=True, handoff=handoff, ndk=ndk))

    def test_stale_route_witness_refused_before_install(self):
        self.trace.write_bytes(b'HH46')
        args = SimpleNamespace(disposable=True, handoff=True, ndk=Path('ndk'),
                               xhttp=self.trace.with_suffix(''))
        install = Mock()
        with patch.dict(runner.PREP, guard=lambda **_: self.links()), patch.dict(runner.SIGNED, candidate=lambda _: ('apk', 1)), \
                patch.object(runner, 'fixture', return_value=(b'profile', b'fresh')), \
                patch.dict(VPN['UPGRADE'], install=install), self.assertRaisesRegex(LAB['Failure'], 'stale'):
            runner.run(args)
        install.assert_not_called()

    @staticmethod
    def home(timestamp):
        return [{'content-desc': text} for text in
                ('Отключить VPN', 'Туннель запущен', VPN['NAME'], 'Время сеанса ' + timestamp)]

    def test_timer_requires_advancing_live_readings_before_handoff(self):
        self.scenario.check_timer = True
        screens = Mock(return_value=[self.home('00:00:59'), self.home('00:00:59'), self.home('00:01:00')])
        with patch.dict(VPN['SUB'], app_screens=screens):
            self.scenario.exercise(b'profile')
        screens.assert_called_once_with(timeout=30)
        self.assertEqual(self.trace.read_bytes(), b'HH46' * 5)

    def test_invalid_frozen_or_unrelated_time_cannot_start_handoff(self):
        self.scenario.check_timer = True
        initial = self.home('00:00:02')
        later = self.home('00:00:03')
        for sample in (initial, later[1:], later[:-1], later + later[-1:],
                       self.home('00:00:01'), self.home('00:00:60'),
                       self.home('private-marker'), later + [{'text': 'Подключить VPN'}]):
            with patch.dict(VPN['SUB'], app_screens=lambda **_: [initial, sample]), \
                    self.assertRaises(LAB['Failure']) as raised:
                self.scenario.exercise(b'profile')
            self.assertNotIn('private-marker', str(raised.exception))
            self.assertEqual(self.commands, [])
            self.assertEqual(self.probes, [])

    def test_complete_cycle_and_new_vpn(self):
        self.scenario.exercise(b'profile')
        self.assertEqual(self.trace.read_bytes(), b'HH46' * 5)
        self.assertEqual(self.probes, [(LAB[family], offline) for offline in
                                       (False, False, False, True, False, False)
                                       for family in ('IPV4', 'IPV6')])
        self.assertEqual([call.kwargs['interface'] for call in self.active.call_args_list],
                         ['wlan0', 'eth0', 'wlan0', 'wlan0', 'wlan0'])
        self.assertEqual(self.commands, ['svc wifi disable', 'svc wifi enable', 'svc data disable',
                                        'svc wifi disable', 'svc wifi enable', 'svc data enable'])

    def test_cached_dns_reply_without_new_packet_fails_and_restores_wifi(self):
        def cached(*args):
            if self.wifi:
                return self.exchange(*args)
            return b'DATA\n' + VPN['PEER']['dns_reply'](args[-1])[1]
        with patch.dict(VPN['ROUTES'], exchange=cached), self.assertRaisesRegex(LAB['Failure'], 'stale'):
            self.scenario.exercise(b'profile')
        self.assertTrue(self.wifi)
        self.assertEqual(self.trace.read_bytes(), b'HH46HH')

    def test_offline_request_reaching_origin_fails_and_restores_both_links(self):
        def late(*args, **kwargs):
            self.http(*args, **kwargs)
            if kwargs.get('offline_tun'):
                self.trace.write_bytes(self.trace.read_bytes() + b'H')
        with patch.dict(LAB, http=late), self.assertRaisesRegex(LAB['Failure'], 'stale'):
            self.scenario.exercise(b'profile')
        self.assertTrue(self.wifi and self.mobile)

    def test_stale_sni_or_duplicate_http_does_not_count(self):
        def http(*args, **kwargs):
            self.trace.write_bytes(self.trace.read_bytes() + marker)
        for marker, reason in ((b'H', 'ClientHello'), (b'HH', 'stale')):
            self.trace.write_bytes(b'')
            self.scenario.expected = b''
            with self.subTest(marker=marker), patch.dict(LAB, http=http), self.assertRaisesRegex(
                    LAB['Failure'], reason):
                self.scenario.exercise(b'profile')

    def test_wrong_session_or_stale_reconnect_fails(self):
        self.scenario.session()
        self.network = '103'
        with self.assertRaisesRegex(LAB['Failure'], 'changed during handoff'):
            self.scenario.check_session()
        with patch.dict(LAB, tap=Mock()), self.assertRaisesRegex(LAB['Failure'], 'new VPN'):
            self.scenario.exercise(b'profile')

    def test_single_request_without_receive_counter_fails(self):
        def counters():
            current = self.counters()
            if self.trace.read_bytes() == b'HH4':
                current['tun0'] = (2, 3)
            return current
        with patch.dict(LAB, counters=counters), self.assertRaisesRegex(LAB['Failure'], 'bidirectional'):
            self.scenario.exercise(b'profile')
        self.assertEqual(self.trace.read_bytes(), b'HH4')


if __name__ == '__main__':
    unittest.main()
