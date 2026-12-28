"""Offline checks for the opt-in XHTTP UDP source reuse matrix."""
import importlib.util
import os
from pathlib import Path
import sys
import unittest
from unittest.mock import patch

spec = importlib.util.spec_from_file_location('lab', Path(__file__).parents[1] / 'test-linux-network.py')
lab = importlib.util.module_from_spec(spec)
spec.loader.exec_module(lab)


class UDPReuseTest(unittest.TestCase):
    def setUp(self):
        for mock in (patch.dict(os.environ, VELUM_TEST_UDP_REUSE='1'),
                     patch.object(lab, 'require_isolation'),
                     patch.object(lab.socket, 'socket'),
                     patch.object(lab.subprocess, 'run')):
            mock.start()
            self.addCleanup(mock.stop)
        lab.socket.socket.return_value.__enter__.return_value.getsockname.return_value = ('192.0.2.1', 12345)

    def check_policy(self, selected=False):
        lab.check_udp_reuse('launcher', '198.19.0.2', '198.18.0.1', selected=selected)

    def test_disabled(self):
        os.environ['VELUM_TEST_UDP_REUSE'] = 'true'
        self.check_policy()
        lab.socket.socket.assert_not_called()
        lab.subprocess.run.assert_not_called()

    def test_matrix(self):
        nonces = set()
        tuples = set()
        for selected in (False, True):
            launcher, python = ('198.18.0.1', '198.19.0.2')
            if selected:
                launcher, python = python, launcher
            peers = iter([launcher, python, launcher] * 2)

            def echo(command, **kwargs):
                return lab.subprocess.CompletedProcess(command, 0, (command[-1] + next(peers)).encode())

            lab.subprocess.run.side_effect = echo
            lab.subprocess.run.reset_mock()
            self.check_policy(selected)
            lab.require_isolation.assert_called_with(is_peer=False)
            calls = [call.args[0] for call in lab.subprocess.run.call_args_list]
            self.assertEqual(len(calls), 6)
            for mode, group in [('connected', calls[:3]), ('sendto', calls[3:])]:
                self.assertEqual([cmd[0] for cmd in group], ['launcher', sys.executable, 'launcher'])
                self.assertEqual(len({tuple(cmd[-5:-2]) for cmd in group}), 1)
                for cmd in group:
                    source, port, target, method, nonce = cmd[-5:]
                    self.assertEqual((source, target, method), ('192.0.2.1', '198.19.0.2', mode))
                    tuples.add((source, port))
                    nonces.add(nonce)
        self.assertEqual(len(nonces), 12)
        self.assertEqual(len(tuples), 4)

    def test_stale_reply_and_wrong_peer(self):
        def stale(command, **kwargs):
            return lab.subprocess.CompletedProcess(command, 0, b'previous198.18.0.1')

        def wrong(command, **kwargs):
            return lab.subprocess.CompletedProcess(command, 0, (command[-1] + '198.19.0.2').encode())

        for reply, message in [(stale, 'received stale payload'),
                               (wrong, 'fresh nonce, expected direct, observed proxy')]:
            lab.subprocess.run.side_effect = reply
            with self.assertRaisesRegex(AssertionError, 'direct connected step 1 ' + message):
                self.check_policy()


if __name__ == '__main__':
    unittest.main()
