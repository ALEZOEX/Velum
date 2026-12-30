"""Offline model of the signed live Geo switch. No adb, sockets or APKs."""
from argparse import Namespace
from collections import Counter
from contextlib import nullcontext
import importlib.util
import json
from pathlib import Path
import struct
import unittest
from unittest.mock import Mock, call, patch


spec = importlib.util.spec_from_file_location(
    'geo_switch', Path(__file__).resolve().parents[1] / 'test-android-signed-geo-switch.py')
lab = importlib.util.module_from_spec(spec)
spec.loader.exec_module(lab)
Failure = lab.LAB['Failure']


class SwitchTests(unittest.TestCase):
    def setUp(self):
        for target in ('subprocess.Popen', 'socket.socket'):
            self.enterContext(patch(target, side_effect=AssertionError('Offline only')))
        self.enterContext(patch('builtins.print'))
        self.args = Namespace(disposable=True, ndk=Path('ndk'), snapshots=Path('snapshots'))
        e = self.e = Mock()
        e.candidate.return_value = ('signed.apk', 19007)
        e.fixtures.return_value = (b'old', b'new', b'damaged')
        e.ui.side_effect = lambda text, *a, **kw: text
        e.control.side_effect = lambda name, count: 'row-' + name
        e.tap.side_effect = self.tap
        e.pick.return_value = nullcontext()
        e.sink.side_effect = self.sink
        self.hits = Counter()
        e.peer.return_value = nullcontext(self.hits.copy)
        e.probe.return_value = nullcontext()
        e.exchange.side_effect = self.exchange
        e.connection.side_effect = lambda: (('vpn', 'tun0'), (e.exchange.call_count,) * 2)
        e.exercise.side_effect = lambda snapshot, callback: callback(snapshot)
        self.enterContext(patch.dict(vars(lab), shell=e.shell, tap=e.tap, ui=e.ui))
        self.enterContext(patch.dict(lab.PREP, guard=e.guard))
        self.enterContext(patch.dict(lab.PREP['PEER'], isolation=e.isolation))
        self.enterContext(patch.dict(lab.SIGNED, candidate=e.candidate))
        self.enterContext(patch.dict(lab.UPGRADE, guard=e.check, launch=e.launch, install=e.install))
        self.enterContext(patch.dict(lab.CATALOG, control=e.control))
        self.enterContext(patch.dict(lab.LAB, active=e.active, expect_tunnels=e.tunnels))
        self.enterContext(patch.dict(lab.TRAFFIC, guest_probe=e.probe, direct_sink=e.sink))
        self.enterContext(patch.dict(lab.PEER, enable_geo=e.enable, route_peer=e.peer, GEO_TCP=set()))
        self.enterContext(patch.dict(lab.ROUTES, connection=e.connection, exchange=e.exchange))
        self.enterContext(patch.dict(lab.VPN, exercise=e.exercise))
        self.enterContext(patch.dict(lab.REV, stop=e.stop, install_profile=e.profile,
                                     fixtures=e.fixtures, pick=e.pick, choose=e.choose,
                                     restart_catalog=e.catalog))
        self.policy = 'old'
        self.fault = ''
        self.changes = []
        self.starts = 0

    def sink(self, accepted, *, address):
        self.accepted = accepted
        return nullcontext(address.encode())

    def tap(self, label):
        if label == 'Подключить VPN':
            self.starts += 1
            if self.starts == 1 or self.fault == 'lost policy':
                self.policy = 'new'
        if label == 'Переподключиться' or (label == 'Отмена' and self.fault == 'cancel'):
            self.policy = 'local' if self.policy == 'new' else 'new'
            if self.starts == 2 and self.fault == 'lost revision':
                self.policy = 'old'
            self.changes.append(self.policy)

    def exchange(self, protocol, address, port, payload):
        local = self.policy == 'local'
        if protocol == 'UDP':
            self.assertEqual((address, port), ('172.28.0.2', 53))
            key, reply = lab.PEER['dns_reply'](payload)
            if local and key[1] == 'sub.route.test':
                if self.fault == 'DNS leak' and key[0] == 'AAAA':
                    self.hits[key] += 1
                if self.fault != 'DNS allowed':
                    reply = payload[:2] + struct.pack('!H', 0x8105) + payload[4:]
            else:
                self.hits[key] += 1
            return b'DATA\n' + reply
        self.assertEqual(port, 18080)
        self.assertIn(b'Host: ' + address.encode() + b'\r\n', payload)
        if local and address == '2.27.74.17':
            if self.fault == 'direct reset':
                self.accepted.set()
            if self.fault == 'proxy reset':
                self.hits[protocol, address, port] += 1
            return b'' if self.fault == 'empty' else b'RESET\n'
        direct = {'2.16.21.17', '2.27.74.17' if self.policy == 'new' else '31.40.201.17'}
        if protocol == 'PREFLIGHT' or (not local and address in direct):
            self.accepted.set()
            return b'DATA\n' + address.encode() + payload
        self.hits[protocol, address, port] += 1
        return b'DATA\n' + payload

    def test_signed_flow(self):
        lab.run(self.args)
        e = self.e
        self.assertEqual(self.changes, ['local', 'new'])
        self.assertEqual(e.tunnels.call_args_list, [call(0)] * 2)
        self.assertEqual(self.hits['TCP', '2.16.21.17', 18080], 3)
        self.assertEqual(self.hits['TCP', '2.27.74.17', 18080], 1)
        self.assertEqual(self.hits['TCP', '31.40.201.17', 18080], 5)
        for kind in ('A', 'AAAA'):
            self.assertEqual(self.hits[kind, 'sub.route.test'], 2)
            self.assertEqual(self.hits[kind, 'other.test'], 4)
            self.assertEqual(self.hits[kind, 'route.test'], 1)
        self.assertEqual(json.loads(lab.POLICY)['rules'], [
            dict(type='domainExact', value='sub.route.test', action='block'),
            dict(type='ip', value='2.27.74.17', action='block'),
            dict(type='ip', value='2.16.21.17', action='proxy'),
        ])
        timeline = iter(e.mock_calls)
        for step in (call.guard(disposable_local=True), call.candidate(self.args),
                     call.fixtures(self.args.snapshots), call.install('signed.apk', 19007, replace=False),
                     call.profile(b'old', b'damaged'), call.catalog(lab.REV['OLD']),
                     call.pick(lab.REV['STAGE'], b'new'), call.choose(lab.REV['OLD'], lab.REV['NEW']),
                     call.catalog(lab.REV['NEW']), call.pick('Импорт из файла', lab.POLICY),
                     call.tap('Подключить VPN'), call.tap(lab.LOCAL), call.tap('Переподключиться'),
                     call.tap(lab.GEO), call.tap('Отмена'), call.tunnels(0), call.stop(),
                     call.launch('VelumLab'), call.tap('Подключить VPN'), call.tap(lab.GEO),
                     call.tap('Переподключиться'), call.tunnels(0)):
            self.assertIn(step, timeline)

    def fail_with(self, fault, message, sessions=1):
        self.fault = fault
        with self.assertRaisesRegex((Failure, lab.ROUTES['LAB']['Failure']), message):
            lab.run(self.args)
        self.assertEqual(self.e.tunnels.call_args_list, [call(0)] * sessions)

    def test_direct_reset_fails_even_without_response_data(self):
        self.fail_with('direct reset', 'Direct connection')

    def test_proxy_reset_fails(self):
        self.fail_with('proxy reset', 'peer counters')

    def test_empty_output_is_not_rejection(self):
        self.fail_with('empty', 'TCP rejection')

    def test_forwarded_aaaa_with_refused_response_fails(self):
        self.fail_with('DNS leak', 'peer counters')

    def test_dns_answer_without_peer_fails(self):
        self.fail_with('DNS allowed', 'Wrong DNS')

    def test_cancel_must_not_enable_direct(self):
        self.fail_with('cancel', 'TCP witness')

    def test_restart_must_keep_policy(self):
        self.fail_with('lost policy', 'TCP witness', 2)

    def test_return_must_use_updated_revision(self):
        self.fail_with('lost revision', 'TCP witness', 2)

    def test_replaced_network_fails_and_disconnects(self):
        self.e.connection.side_effect = [
            (('vpn', 'tun0'), (0, 0)), (('vpn', 'tun0'), (1, 1)),
            (('vpn', 'tun0'), (2, 2)), (('other', 'tun0'), (3, 3))]
        self.fail_with('', 'VPN network')

    def test_cleanup_on_another_screen_does_not_hide_switch_failure(self):
        def blocked(text, *args, **kwargs):
            if text == 'Переподключиться':
                raise Failure('profile confirmation missing')
            if text == 'Отключить VPN':
                raise Failure('home not visible')
            return text

        self.e.ui.side_effect = blocked
        with self.assertRaisesRegex(Failure, 'profile confirmation missing'):
            lab.run(self.args)
        self.assertIn(call('Отключить VPN', 'VelumLab', unique=True),
                      self.e.ui.call_args_list)

    def test_disconnect_failure_still_fails_successful_switch(self):
        def blocked(text, *args, **kwargs):
            if text == 'Отключить VPN':
                raise Failure('cannot disconnect')
            return text

        self.e.ui.side_effect = blocked
        with self.assertRaisesRegex(Failure, 'cannot disconnect'):
            lab.run(self.args)

    def test_untrusted_candidate_stops_before_sinks_or_install(self):
        self.e.candidate.side_effect = Failure('signature')
        with self.assertRaisesRegex(Failure, 'signature'):
            lab.run(self.args)
        self.e.sink.assert_not_called()
        self.e.install.assert_not_called()


if __name__ == '__main__':
    unittest.main()
