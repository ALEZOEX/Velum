"""Offline tests only. No sockets, adapter, WFP or child processes."""
from copy import deepcopy
import os
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

import windows_wfp_virtual as lab


class VirtualTest(unittest.TestCase):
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
                patch.object(lab.time, 'sleep'), patch.object(lab, 'exercise', side_effect=RuntimeError('probe error')):
            with self.assertRaisesRegex(RuntimeError, 'probe error'):
                lab.run()
            self.assertEqual(snap.call_count, 3)
            self.assertEqual(list(Path(temp).iterdir()), [])


if __name__ == '__main__':
    unittest.main()
