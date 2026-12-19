"""Offline checks for the Android packet oracle. No ADB or VPN calls."""
import importlib.util
import unittest
from contextlib import redirect_stdout
from io import StringIO
from pathlib import Path
from unittest.mock import patch

spec = importlib.util.spec_from_file_location(
    'probe', Path(__file__).resolve().parents[1] / 'test-android-wireguard.py')
probe = importlib.util.module_from_spec(spec)
spec.loader.exec_module(probe)
Failure = probe.LAB['Failure']


class PeerEvidence(unittest.TestCase):
    def setUp(self):
        self.before = dict(http4=5, http6=5, udp4=5, udp6=5, dnsA=5, dnsAAAA=5, peerPid=33, rejected=0)
        self.after = dict(http4=6, http6=6, udp4=6, udp6=6, dnsA=6, dnsAAAA=6, peerPid=33, rejected=0)

    def test_all_protocols_require_new_packets(self):
        probe.check_counters(self.before, self.after, require_dns=True)
        for key in ('http4', 'http6', 'udp4', 'udp6', 'dnsA', 'dnsAAAA'):
            stale = {**self.after, key: 5}
            with self.subTest(key=key), self.assertRaises(Failure):
                probe.check_counters(self.before, stale, require_dns=True)

    def test_only_cached_dns_can_skip_increments(self):
        cached = dict(self.after, dnsAAAA=5, dnsA=5)
        probe.check_counters(self.before, cached, require_dns=False)
        for key, value in (('dnsA', 4), ('peerPid', 34), ('udp6', 5), ('rejected', 1), ('http4', True)):
            with self.subTest(key=key), self.assertRaises(Failure):
                probe.check_counters(self.before, {**cached, key: value}, require_dns=False)

    def test_unisolated_guest_exits_before_adb(self):
        with patch.dict(probe.PEER, isolation=lambda: probe.require(False, 'isolation')), \
                patch.dict(probe.LOCK, ready=self.fail), self.assertRaisesRegex(Failure, 'isolation'):
            probe.guard()

    def check(self, data, mode=''):
        with patch.object(probe, 'shell', return_value=data), redirect_stdout(StringIO()):
            probe.witness(mode)

    def test_only_explicit_permission_errors_count_as_lockdown(self):
        for error in ('EACCES', 'EPERM'):
            self.check(f'LOCKDOWN-UDP PASS {error}\n\nRC=0'.encode(), 'lockdown-udp')
        for data in (b'LOCKDOWN-UDP PASS', b'LOCKDOWN-UDP FAIL', b'LOCKDOWN-UDP TIMEOUT'):
            with self.assertRaises(Failure):
                self.check(data + b'\n\nRC=0', 'lockdown-udp')

    def test_exit_status_and_all_guest_replies_required(self):
        good = ''.join(name + ' PASS\n' for name in probe.TRAFFIC).encode()
        self.check(good + b'\nRC=0')
        for bad in (good, good + b'\nRC=1', (good + b'\nRC=0').replace(b'UDP4 PASS\n', b''),
                    good.replace(b'DNS6-AAAA PASS', b'DNS6-AAAA FAIL') + b'\nRC=0'):
            with self.assertRaises(Failure):
                self.check(bad)


if __name__ == '__main__':
    unittest.main()
