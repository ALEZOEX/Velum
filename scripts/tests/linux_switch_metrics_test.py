#!/usr/bin/env python3
"""Offline tests for the network fixture CLI, isolation checks and statistics."""
import contextlib
import importlib.util
import io
from pathlib import Path
import sys
import unittest
from unittest.mock import patch


script = Path(__file__).resolve().parents[1] / 'test-linux-network.py'
spec = importlib.util.spec_from_file_location('velum_network', script)
lab = importlib.util.module_from_spec(spec)
spec.loader.exec_module(lab)


class SwitchMetricsTest(unittest.TestCase):
    def test_nearest_rank_in_milliseconds(self):
        samples = [n * 1_000_000 for n in range(20, 0, -1)]
        self.assertEqual(lab.latency_summary(samples), {'n': 20, 'p50': 10, 'p95': 19, 'maximum': 20})
        self.assertEqual(lab.latency_summary([1234567])['p95'], 1.235)
        with self.assertRaises(ValueError):
            lab.latency_summary([])

    def test_invalid_cycles_never_start_the_fixture(self):
        with patch.object(lab.subprocess, 'run') as run, contextlib.redirect_stderr(io.StringIO()):
            for value in ('0', '-1', '1.5', 'many'):
                with self.subTest(value=value), self.assertRaises(SystemExit) as error:
                    lab.main(['--switch-cycles', value])
                self.assertEqual(error.exception.code, 2)
            run.assert_not_called()

    def test_sni_only_cannot_skip_requested_checks(self):
        with patch.object(lab.subprocess, 'run') as run, contextlib.redirect_stderr(io.StringIO()):
            for option in (['--geo-dir', 'unused'], ['--switch-cycles', '1']):
                with self.subTest(option=option), self.assertRaises(SystemExit) as error:
                    lab.main(['--sni-only', *option])
                self.assertEqual(error.exception.code, 2)
            run.assert_not_called()

    @unittest.skipUnless(sys.platform == 'linux', 'Linux namespaces')
    @patch.object(lab.os, 'geteuid', return_value=0)
    @patch.object(lab.os, 'readlink', return_value='host')
    def test_internal_commands_reject_missing_or_unchanged_namespaces(self, *_):
        host = {'VELUM_NETWORK_HOST_' + kind + 'NS': 'host' for kind in ('NET', 'MNT', 'PID')}
        for args in (['--isolated', '--switch-cycles', '1'], ['--isolated', '--sni-only'], ['--peer', 'unused']):
            for markers in ({}, host):
                with self.subTest(args=args, markers=markers), patch.dict(lab.os.environ, markers, clear=True):
                    with patch.object(lab, 'wait_for') as wait, patch.object(lab, 'run') as run, \
                            patch.object(lab.socket, 'if_nameindex') as interfaces:
                        with self.assertRaisesRegex(RuntimeError, 'namespace'):
                            lab.main(args)
                        wait.assert_not_called()
                        run.assert_not_called()
                        interfaces.assert_not_called()

    @unittest.skipUnless(sys.platform == 'linux', 'Linux namespaces')
    def test_peer_must_be_separate_from_client_even_with_f10_markers(self):
        markers = {'VELUM_F10_HOST_' + kind + 'NS': 'host' for kind in ('NET', 'MNT', 'PID')}
        with patch.dict(lab.os.environ, markers, clear=True), \
                patch.object(lab.os, 'geteuid', return_value=0), \
                patch.object(lab.os, 'getppid', return_value=1), \
                patch.object(lab.os, 'readlink', return_value='client'), \
                patch.object(lab, 'wait_for') as wait:
            with self.assertRaisesRegex(RuntimeError, 'Peer requires'):
                lab.main(['--peer', 'unused'])
            wait.assert_not_called()


if __name__ == '__main__':
    unittest.main()
