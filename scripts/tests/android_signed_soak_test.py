"""Offline checks for signed VPN sampling. No Android guest or sockets."""
from argparse import Namespace
from contextlib import nullcontext
import importlib.util
from io import StringIO
import json
from pathlib import Path
import unittest
from unittest.mock import Mock, patch

spec = importlib.util.spec_from_file_location(
    'soak', Path(__file__).resolve().parents[1] / 'test-android-signed-soak.py')
soak = importlib.util.module_from_spec(spec)
spec.loader.exec_module(soak)
Failure = soak.LAB['Failure']
ARGS = ['--disposable', '--previous', 'alpha5.apk', '--apk', 'candidate.apk', '--preview', '8']


def stat(user=10, start=900):
    return (f'123 (app ) velum) S 1 2 3 4 5 6 7 8 9 10 {user} 3 '
            f'100 200 20 0 8 0 {start} 1234 5678\n').encode()


class SignedSoak(unittest.TestCase):
    def setUp(self):
        for target in ('subprocess.Popen', 'socket.socket'):
            self.enterContext(patch(target, side_effect=AssertionError('Offline only')))
        self.now = 0
        self.enterContext(patch.object(soak.time, 'monotonic', lambda: self.now))
        self.enterContext(patch.object(soak.time, 'sleep', self.pause))
        self.probes = []
        self.server = Namespace()
        self.report = dict(samples=[])
        self.args = Namespace(seconds=15, interval=10)
        self.guest = Mock(return_value=(b'boot', 10123))
        self.owner = Mock(return_value=b'123')
        self.enterContext(patch.dict(soak.REC, guest=self.guest, owner=self.owner))
        self.enterContext(patch.dict(soak.LAB, http=self.http))
        self.connection = Mock(side_effect=lambda: (('101', 'tun0'), (len(self.probes), 2*len(self.probes))))
        self.enterContext(patch.dict(soak.REC['ROUTES'], connection=self.connection))
        self.stat = Mock(return_value=stat())
        self.fds = b'12\n'
        self.summary = b'** MEMINFO in pid 123 [app.velum] **\n TOTAL PSS: 500 TOTAL RSS: 900'
        self.enterContext(patch.object(soak, 'shell', side_effect=self.shell))

    def shell(self, command):
        self.assertNotIn('run-as', command)
        if command == 'dumpsys meminfo -s 123':
            return self.summary
        if '/proc/123/fd' in command:
            return self.fds
        self.assertTrue(command.startswith('cat /proc/123/stat '))
        return self.stat()

    def pause(self, seconds):
        self.now += seconds

    def http(self, address, nonce):
        self.assertEqual(self.server.nonce, nonce)
        self.probes.append((address, nonce))

    def exercise(self):
        soak.observe(self.server, 19007, self.args, self.report)

    def test_rounds_dual_stack_and_measurements(self):
        self.stat.side_effect = [stat(), stat(20), stat(30)]
        self.exercise()
        self.assertEqual([addr for addr, _ in self.probes], [soak.LAB['IPV4'], soak.LAB['IPV6']] * 3)
        self.assertEqual(len(set(nonce for _, nonce in self.probes)), 6)
        self.assertEqual([s['at_seconds'] for s in self.report['samples']], [0, 10, 15])
        self.assertEqual([s['cpu_ticks'] for s in self.report['samples']], [13, 23, 33])
        self.assertEqual(self.report['samples'][-1], dict(
            at_seconds=15, tun_rx_bytes=6, tun_tx_bytes=12, pss_kib=500, rss_kib=900,
            cpu_ticks=33, fds=12))

    def test_optional_denial_and_mandatory_memory(self):
        self.stat.return_value = self.fds = b''
        self.exercise()
        for sample in self.report['samples']:
            self.assertIsNone(sample['cpu_ticks'])
            self.assertIsNone(sample['fds'])
        self.summary = self.summary.replace(b'123', b'124')
        with self.assertRaises(Failure):
            soak.resources(123)

    def test_restart_counter_reset_and_malformed_stat(self):
        for samples in ([stat(), b'', stat(start=901)], [stat(), stat(5)], [b'bad']):
            self.stat.side_effect = samples
            with self.assertRaises(Failure):
                self.exercise()

    def test_session_change_or_stalled_direction_is_fatal(self):
        for last in [(('102', 'tun0'), (2, 4)), (('101', 'tun1'), (2, 4)),
                     (('101', 'tun0'), (0, 4))]:
            self.connection.side_effect = [(('101', 'tun0'), (0, 0))] * 2 + [last]
            with self.assertRaises(Failure):
                self.exercise()
        self.connection.side_effect = [(('101', 'tun0'), counts)
                                       for counts in [(0, 0), (0, 0), (2, 4), (1, 4)]]
        with self.assertRaisesRegex(Failure, 'between probes'):
            self.exercise()

    def test_guest_and_service_pid_must_match(self):
        self.owner.side_effect = [b'123', b'123', b'124']
        with self.assertRaises(Failure):
            self.exercise()
        self.owner.side_effect = None
        self.guest.side_effect = [(b'boot', 10123), (b'new-boot', 10123)]
        with self.assertRaisesRegex(Failure, 'Guest changed'):
            self.exercise()

    def test_cli_installs_candidate_and_stops_fixture_on_probe_failure(self):
        server, install, configure = Mock(), Mock(), Mock()
        self.enterContext(patch.dict(soak.REC['PREP'], guard=Mock()))
        self.enterContext(patch.dict(soak.SIGNED, candidate=lambda args: (args.apk, 19007)))
        self.enterContext(patch.dict(soak.REC['UPGRADE'], install=install))
        self.enterContext(patch.dict(soak.REC, configure=configure))
        self.enterContext(patch.object(soak.peer, 'isolated', return_value=True))
        self.enterContext(patch.object(soak.peer, 'Server', return_value=nullcontext(server)))
        self.enterContext(patch.dict(soak.LAB, http=Mock(side_effect=Failure('secret'))))
        with patch('sys.stdout', new_callable=StringIO) as out:
            self.assertEqual(soak.main(ARGS), 1)
        install.assert_called_once_with(Path('candidate.apk'), 19007, replace=False)
        configure.assert_called_once_with('normal')
        server.shutdown.assert_called_once_with()
        self.assertEqual(json.loads(out.getvalue())['stage'], 'ipv4')
        self.assertNotIn('secret', out.getvalue())

    def test_bounds_and_guard_before_candidate(self):
        with patch.object(soak, 'run') as run, patch('sys.stderr', new_callable=StringIO):
            for args in (ARGS[1:], ARGS + ['--interval', '0'], ARGS + ['--seconds', '3601'],
                         ARGS + ['--seconds', '301', '--interval', '5']):
                with self.assertRaises(SystemExit):
                    soak.main(args)
            run.assert_not_called()
        guard = Mock(side_effect=Failure('secret'))
        candidate = Mock(side_effect=Failure('secret'))
        with patch.dict(soak.REC['PREP'], guard=guard), patch.dict(soak.SIGNED, candidate=candidate):
            for stage in ('guard', 'candidate'):
                with patch('sys.stdout', new_callable=StringIO) as out:
                    self.assertEqual(soak.main(ARGS), 1)
                self.assertNotIn('secret', out.getvalue())
                self.assertEqual(json.loads(out.getvalue())['stage'], stage)
                guard.assert_called_with(disposable_local=True)
                if stage == 'guard':
                    candidate.assert_not_called()
                    guard.side_effect = None
            self.assertEqual(candidate.call_args.args[0].preview, 8)


if __name__ == '__main__':
    unittest.main()
