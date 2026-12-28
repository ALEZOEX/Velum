"""Offline checks for the XHTTP UDP source reuse matrix."""
import importlib.util
from pathlib import Path
import sys
import unittest
from unittest.mock import patch

spec = importlib.util.spec_from_file_location('lab', Path(__file__).parents[1] / 'test-linux-network.py')
lab = importlib.util.module_from_spec(spec)
spec.loader.exec_module(lab)


class UDPReuseTest(unittest.TestCase):
    def setUp(self):
        for mock in (patch.object(lab, 'require_isolation'),
                     patch.object(lab.socket, 'socket'),
                     patch.object(lab.subprocess, 'run')):
            mock.start()
            self.addCleanup(mock.stop)
        lab.socket.socket.return_value.__enter__.return_value.getsockname.return_value = ('192.0.2.1', 12345)

    def check_policy(self, selected=False, v6=False):
        target, direct = ('fd00:19::2', 'fd00:18::1') if v6 else ('198.19.0.2', '198.18.0.1')
        return lab.check_udp_reuse('launcher', target, direct, selected=selected)

    def test_isolation_precedes_any_socket_or_child(self):
        lab.require_isolation.side_effect = RuntimeError('not isolated')
        with self.assertRaises(RuntimeError):
            self.check_policy()
        lab.socket.socket.assert_not_called()
        lab.subprocess.run.assert_not_called()

    def test_matrix(self):
        nonces = set()
        tuples = set()
        for selected in (False, True):
            for v6 in (False, True):
                direct, proxy = ('fd00:18::1', 'fd00:19::2') if v6 else ('198.18.0.1', '198.19.0.2')
                local = '2001:db8::1' if v6 else '192.0.2.1'
                lab.socket.socket.return_value.__enter__.return_value.getsockname.return_value = (local, 12345)
                peers = iter([direct, proxy, direct] * 2)

                def echo(command, **kwargs):
                    compile(command[4], '<udp-probe>', 'exec')
                    return lab.subprocess.CompletedProcess(command, 0, (command[-1] + next(peers)).encode())

                lab.subprocess.run.side_effect = echo
                lab.subprocess.run.reset_mock()
                self.assertEqual(self.check_policy(selected, v6), [])
                lab.require_isolation.assert_called_with(is_peer=False)
                lab.socket.socket.assert_called_with(lab.socket.AF_INET6 if v6 else lab.socket.AF_INET,
                                                     lab.socket.SOCK_DGRAM)
                calls = [call.args[0] for call in lab.subprocess.run.call_args_list]
                self.assertEqual(len(calls), 6)
                a, b = (sys.executable, 'launcher') if selected else ('launcher', sys.executable)
                for mode, group in [('connected', calls[:3]), ('sendto', calls[3:])]:
                    self.assertEqual([cmd[0] for cmd in group], [a, b, a])
                    self.assertEqual(len({tuple(cmd[-5:-2]) for cmd in group}), 1)
                    for cmd in group:
                        source, port, target, method, nonce = cmd[-5:]
                        self.assertEqual((source, target, method), (local, proxy, mode))
                        tuples.add((source, port))
                        nonces.add(nonce)
        self.assertEqual(len(nonces), 24)
        self.assertEqual(len(tuples), 8)

    def test_stale_reply_and_wrong_peer(self):
        def stale(command, **kwargs):
            return lab.subprocess.CompletedProcess(command, 0, b'previous198.18.0.1')

        def always_direct(command, **kwargs):
            return lab.subprocess.CompletedProcess(command, 0, (command[-1] + '198.18.0.1').encode())

        lab.subprocess.run.side_effect = stale
        with self.assertRaisesRegex(AssertionError, 'direct connected step 1 received stale payload'):
            self.check_policy()
        lab.subprocess.run.side_effect = always_direct
        self.assertEqual(self.check_policy(), [
            f'UDP reuse IPv4 direct {mode} step 2 fresh nonce, expected proxy, observed direct'
            for mode in ('connected', 'sendto')
        ])


if __name__ == '__main__':
    unittest.main()
