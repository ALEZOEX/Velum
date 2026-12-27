"""Offline tests only. No sockets, adapter, WFP or child processes."""
from copy import deepcopy
import os
from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import Mock, patch

sys.path.insert(0, str(Path(__file__).resolve().parent))
import windows_wfp_virtual as lab


class VirtualTest(unittest.TestCase):
    def test_complete_ordered_probe_receipts(self):
        allowed = 'tcp4=connected udp4=delivered dns-udp4=delivered tcp6=connected udp6=delivered dns-udp6=delivered'
        blocked = 'tcp4=WSAEACCES udp4=blocked dns-udp4=blocked tcp6=WSAEACCES udp6=blocked dns-udp6=blocked'
        lines = ['=== RUN   TestHostedVirtualProbe']
        for phase, verdict in [('before', allowed), ('guard', blocked), ('after', allowed)]:
            lines.extend([f'WFP_VIRTUAL_ACK {phase} tcp4', f'WFP_VIRTUAL_ACK {phase} udp4',
                          f'WFP_VIRTUAL_ACK {phase} tcp6', f'WFP_VIRTUAL_ACK {phase} udp6',
                          f'WFP_VIRTUAL_LOOPBACK {phase} {verdict}', f'WFP_CONTROL_CONNECTED {allowed}'])
        lines.extend(['WFP_VIRTUAL_RESTORED', 'PASS'])
        output = '\r\n'.join(lines)
        lab.check_probe_receipts(output)
        for index in range(1, len(lines) - 1):
            with self.subTest(index=index), self.assertRaisesRegex(RuntimeError, 'receipts'):
                lab.check_probe_receipts('\n'.join(lines[:index] + lines[index + 1:]))
        reordered = lines.copy()
        reordered[1], reordered[2] = reordered[2], reordered[1]
        for bad in [
            '\n'.join(reordered),
            output.replace('guard tcp4', 'guard udp4'),
            output.replace(blocked, allowed),
            output.replace(f'WFP_CONTROL_CONNECTED {allowed}', f'WFP_CONTROL_CONNECTED {blocked}'),
            output.replace('LOOPBACK after', 'LOOPBACK before'),
            output + '\nWFP_VIRTUAL_RESTORED',
            'WFP_VIRTUAL_RESTORED',
        ]:
            with self.assertRaisesRegex(RuntimeError, 'receipts'):
                lab.check_probe_receipts(bad)

    def test_userspace_peer_never_uses_an_inbound_tcp_listener(self):
        child = Mock(pid=789)
        child.poll.return_value = None
        with patch.object(lab.runtime, 'powershell', return_value=[]) as query:
            lab.check_userspace_peer(child)
            self.assertIn('OwningProcess -eq 789', query.call_args.args[0])
        for addresses in (None, False, {}, ['0.0.0.0'], ['::'], ['192.0.2.1', '2001:db8:19::1']):
            with self.subTest(addresses=addresses), patch.object(lab.runtime, 'powershell', return_value=addresses):
                with self.assertRaisesRegex(RuntimeError, 'listener'):
                    lab.check_userspace_peer(child)
        child.poll.return_value = 1
        with patch.object(lab.runtime, 'powershell', return_value=[]) as query:
            with self.assertRaisesRegex(RuntimeError, 'exited'):
                lab.check_userspace_peer(child)
            query.assert_not_called()

    def test_firewall_failure_does_not_skip_route_comparison(self):
        with tempfile.TemporaryDirectory() as temp, patch.dict(os.environ, {
            'RUNNER_TEMP': temp, 'GITHUB_JOB': 'wfp', 'VELUM_WFP_TEST_VM': 'disposable-hosted'
        }, clear=True), patch.object(lab.runtime, 'check_vm'), patch.object(lab, 'exercise'), \
                patch.object(lab.runtime, 'powershell', side_effect=[True, False]), \
                patch.object(lab.runtime, 'snapshot', side_effect=[self.before, self.before]) as snap:
            with self.assertRaisesRegex(RuntimeError, 'firewall policy'):
                lab.run()
            self.assertEqual(snap.call_count, 2)

    def test_existing_or_indeterminate_firewall_exception_refuses_the_run(self):
        with patch.object(lab.runtime, 'powershell') as query:
            for value in (False, None, [], 1):
                query.return_value = value
                with self.assertRaisesRegex(RuntimeError, 'firewall policy'):
                    lab.check_no_firewall_exceptions()
            query.return_value = True
            lab.check_no_firewall_exceptions()
            self.assertIn('PersistentStore', query.call_args.args[0])
            self.assertIn('ActiveStore', query.call_args.args[0])

    def test_refuse_a_stock_core_before_execution(self):
        with patch.object(lab.subprocess, 'check_output', return_value='dep\tgithub.com/sagernet/sing-tun\tv0.7.3\n') as info:
            with self.assertRaisesRegex(RuntimeError, 'autoconfiguration disabled'):
                lab.exercise(Path('vm'), None, None, None)
            self.assertEqual(info.call_count, 1)
            self.assertEqual(info.call_args.args[0][:3], ['go', 'version', '-m'])

    def setUp(self):
        self.before = {'dns': ['3|2|10.0.0.1'], 'routes': ['3|0.0.0.0/0|10.0.0.1|20|10'],
                       'adapter': [], 'source': []}
        self.active = deepcopy(self.before)
        self.active.update(adapter=[7], source=[7])
        self.active['routes'].extend(['7|192.0.2.0/30|0.0.0.0|256|15', '7|2001:db8:19::/126|::|256|15',
                                     '7|2001:db8:19::1/128|::|256|15', '7|fe80::/64|::|256|15'])

    def test_explicit_gate(self):
        with patch.dict(os.environ, {}, clear=True), patch.object(lab.runtime, 'check_vm') as check:
            with self.assertRaises(RuntimeError):
                lab.run()
            check.assert_not_called()
        with patch.object(lab.runtime, 'powershell') as ps:
            with self.assertRaises(RuntimeError):
                lab.runtime.snapshot('Ethernet')
            ps.assert_not_called()
            lab.runtime.snapshot()
            self.assertIn("Name -eq 'Velum-CI'", ps.call_args.args[0])
            lab.runtime.snapshot('Velum')
            self.assertIn("Name -eq 'Velum'", ps.call_args.args[0])

    def test_fixed_peer_only(self):
        config = lab.config(1111, 2222)
        inbound, = config['inbounds']
        self.assertEqual(inbound['interface_name'], 'Velum')
        self.assertEqual(inbound['stack'], 'gvisor')
        self.assertEqual(lab.runtime.tun_config(1111)['inbounds'][0]['stack'], 'system')
        self.assertEqual(inbound['address'], ['192.0.2.1/30', '2001:db8:19::1/126'])
        self.assertFalse(inbound['auto_route'] or inbound['strict_route'])
        rules = config['route']['rules']
        self.assertEqual(len(rules), 3)
        self.assertEqual(rules[-1], {'action': 'reject'})
        for rule, peer, port in zip(rules[:2], ['192.0.2.2/32', '2001:db8:19::2/128'], [1111, 2222]):
            self.assertEqual(rule, {'inbound': ['probe'], 'ip_cidr': [peer], 'network': ['tcp', 'udp'],
                                    'port': 18080, 'action': 'route', 'outbound': 'local',
                                    'override_address': '127.0.0.1', 'override_port': port})

    def test_address_conflicts_and_route_changes(self):
        lab.baseline(self.before)
        self.assertEqual(lab.active_index(self.before, self.active), 7)
        for prefix in ('192.0.2.0/24', '2001:db8::/32'):
            conflict = deepcopy(self.before)
            conflict['routes'].append(f'3|{prefix}|::|10|10')
            with self.subTest(prefix=prefix), self.assertRaises(RuntimeError):
                lab.baseline(conflict)
        for row in ('7|192.0.2.2/32|0.0.0.0', '7|2001:db8:19::2/128|::', '7|::/0|::',
                    '3|2001:db8:19::/126|::', '7|2001:db8:19::/126|fe80::1'):
            changed = deepcopy(self.active)
            changed['routes'].append(row + '|256|15')
            with self.subTest(row=row), self.assertRaises(RuntimeError):
                lab.active_index(self.before, changed)
        self.active['routes'].pop(2)
        with self.assertRaises(lab.runtime.RoutePending):
            lab.active_index(self.before, self.active)

    def test_baseline_checked_even_after_failed_probe(self):
        with tempfile.TemporaryDirectory() as temp, patch.dict(os.environ, {
            'RUNNER_TEMP': temp, 'GITHUB_JOB': 'wfp', 'VELUM_WFP_TEST_VM': 'disposable-hosted'
        }, clear=True), patch.object(lab.runtime, 'check_vm'), \
                patch.object(lab.runtime, 'snapshot', side_effect=[self.before, self.active, self.before]) as snap, \
                patch.object(lab.runtime, 'powershell', return_value=True) as firewall, \
                patch.object(lab.time, 'sleep'), patch.object(lab, 'exercise', side_effect=RuntimeError('probe error')):
            with self.assertRaisesRegex(RuntimeError, 'probe error'):
                lab.run()
            self.assertEqual(snap.call_count, 3)
            self.assertEqual(firewall.call_count, 2)
            self.assertEqual(list(Path(temp).iterdir()), [])


if __name__ == '__main__':
    unittest.main()
