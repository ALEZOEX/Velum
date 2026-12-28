"""Offline Windows selected-app checks. Requires the cached daemon/profile dependencies."""
import json
from pathlib import Path
import re
import sys
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parent))
import windows_wireguard_tun as probe


class WindowsSelectedTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.policy = probe.selected_policy()

    def config(self, owner_lab=True):
        return probe.config(('127.0.0.1', 14000), ('private', 'public'),
                            [(10001, 10002), (10003, 10004)], owner_lab=owner_lab, selected=True)

    def test_isolated_routes_preserve_block_and_guard_before_generic_direct(self):
        settings = self.config()
        inbound, = settings['inbounds']
        self.assertEqual(inbound['tag'], 'tun')
        self.assertFalse(inbound['auto_route'])
        self.assertFalse(inbound['strict_route'])
        self.assertNotIn('dns', settings)
        self.assertNotIn('pythonw.exe', json.dumps(settings))
        rules = settings['route']['rules']
        self.assertEqual(len(rules), 13)
        self.assertEqual(rules[:2], [
            {'action': 'reject', 'ip_cidr': [cidr], 'port': [18081]}
            for cidr in ('192.0.2.2/32', '2001:db8:19::2/128')
        ])
        self.assertEqual(rules[-1], {'action': 'reject'})
        for i, proto in enumerate(('tcp', 'udp')):
            guard, direct4, direct6 = rules[6 + 3*i:9 + 3*i]
            self.assertEqual(guard, self.policy[5 + 2*i])
            source, unknown, network = guard['rules']
            self.assertEqual(source, {'inbound': inbound['tag']})
            self.assertEqual(network, {'network': proto})
            self.assertTrue(unknown['invert'])
            known = re.compile(unknown['process_path_regex'][0])
            for path in ('', ':System', ':System Idle Process'):
                self.assertIsNone(known.search(path))
            self.assertTrue(known.search(r'C:\Apps\pythonw.exe'))
            for j, direct in enumerate((direct4, direct6)):
                proxy = rules[2 + i + 2*j]
                local, target = probe.LINKS[j]
                peer, _, witness, bits = probe.wg.HOSTS[j]
                scope = dict(inbound='tun', network=proto, port=[18080, 18081],
                             source_ip_cidr=[f'{local}/{bits}'], ip_cidr=[f'{target}/{bits}'],
                             override_port=10001 + i + 2*j, action='route', udp_connect=bool(i))
                self.assertEqual(proxy, dict(scope, process_name=['python.exe'],
                                             outbound='wg', override_address=peer))
                self.assertEqual(direct, dict(scope, outbound='direct', override_address=witness))

    def test_policy_drift_and_release_path_refused(self):
        rules = self.policy
        for bad in (rules[:2] + [rules[4], rules[2], rules[3]] + rules[5:],
                    rules[:5] + rules[6:], rules[:7] + rules[8:],
                    rules[:-1] + [dict(rules[-1], process_name=['pythonw.exe'])]):
            with patch.object(probe.subprocess, 'check_output', return_value=json.dumps(bad)):
                with self.assertRaisesRegex(RuntimeError, 'Unexpected Windows'):
                    self.config()
        with patch.object(probe.subprocess, 'check_output') as generate:
            with self.assertRaisesRegex(RuntimeError, 'requires the owner lab'):
                self.config(owner_lab=False)
            generate.assert_not_called()

    def test_block_requires_explicit_refusal_and_no_witness_connection(self):
        for link in probe.LINKS:
            with patch.object(probe.socket, 'socket') as sock, patch.object(probe.select, 'select') as ready:
                client = sock.return_value.__enter__.return_value
                origin = object()
                client.connect.side_effect = ConnectionRefusedError()
                ready.return_value = ([], [], [])
                probe.blocked_tcp(17, link, origin)
                client.bind.assert_called_once_with((link[0], 0))
                client.connect.assert_called_once_with((link[1], 18081))
                ready.assert_called_once_with([origin], [], [], 0)
                ready.return_value = ([origin], [], [])
                with self.assertRaisesRegex(RuntimeError, 'reached the origin'):
                    probe.blocked_tcp(17, link, origin)
                client.connect.side_effect = TimeoutError()
                with self.assertRaises(TimeoutError):
                    probe.blocked_tcp(17, link, origin)
                client.connect.side_effect = None
                with self.assertRaisesRegex(RuntimeError, 'bypassed'):
                    probe.blocked_tcp(17, link, origin)


if __name__ == '__main__':
    unittest.main()
