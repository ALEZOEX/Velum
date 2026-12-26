"""Offline checks for process, descriptor and memory accounting in the Linux lab."""
import contextlib
import importlib.util
import io
import json
from pathlib import Path
import tempfile
import unittest
from unittest.mock import Mock, patch


def load(name):
    path = Path(__file__).resolve().parents[1] / (name + '.py')
    spec = importlib.util.spec_from_file_location(name, path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


soak = load('linux_soak')
lab = load('test-linux-network')


class SoakTest(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.proc = self.root / '2'
        (self.proc / 'fd').mkdir(parents=True)
        (self.proc / 'fd/3').touch()

    def test_namespace_accounts_for_reparented_and_unreaped_workers(self):
        for pid, net in [('self', 'client'), ('1', 'client'), ('2', 'client'),
                         ('3', 'peer'), ('4', 'peer'), ('5', 'client')]:
            path = self.root / pid / 'ns'
            path.mkdir(parents=True)
            (path / 'net').symlink_to(net)
        (self.root / '6').mkdir()  # Gone between list and readlink.
        self.assertEqual(soak.client_workers(2, self.root), 1)
        (self.root / '6/stat').touch()  # Unreaped orphan.
        self.assertEqual(soak.client_workers(2, self.root), 2)

    @patch.object(soak.time, 'sleep')
    def test_settle_ignores_short_lived_fds_and_workers(self, sleep):
        baseline = soak.descriptor_ids(self.proc)
        sample = Mock(side_effect=[{'workers': count, 'fds': 1} for count in (1, 0, 0, 0)])
        with patch.object(soak, 'descriptor_ids', side_effect=[baseline, FileNotFoundError, baseline, baseline]):
            _, found = soak.settled(sample, self.proc, baseline)
        self.assertEqual(found, baseline)
        self.assertEqual(sleep.call_count, 3)

    def test_worker_duplicate_or_reused_descriptor_fails_without_exposing_targets(self):
        baseline = soak.descriptor_ids(self.proc)
        fd = self.proc / 'fd/3'
        secret = self.root / 'synthetic-private-name'
        secret.touch()

        def fails(workers, fds):
            # Permit two reads so a wrongly accepted set really could settle.
            with patch.object(soak.time, 'monotonic', side_effect=[0, 0, 9]), patch.object(soak.time, 'sleep'), \
                    self.assertRaisesRegex(AssertionError, f'workers={workers}, fds={fds}') as error:
                soak.settled(lambda: {'workers': workers, 'fds': fds}, self.proc, baseline)
            self.assertNotIn(secret.name, str(error.exception))

        fails(1, 1)
        other = self.proc / 'fd/4'
        other.symlink_to(fd)
        fails(0, 2)
        other.unlink()
        fd.unlink()
        fd.symlink_to(secret)
        fails(0, 1)

    @patch.object(soak.os, 'getpid', return_value=5)
    def test_requires_fixture_pid_before_observing_processes(self, _):
        sample = Mock()
        with self.assertRaisesRegex(RuntimeError, 'PID namespace'):
            soak.measure(Mock(pid=2), sample, Mock(), Mock(), 'one', 'two', 1)
        sample.assert_not_called()

    @patch.object(soak.os, 'getpid', return_value=1)
    @patch.object(soak.time, 'sleep')
    def test_samples_use_the_same_idle_phase_without_an_rss_or_thread_limit(self, *_):
        (self.proc / 'task').mkdir()
        (self.root / 'self/ns').mkdir(parents=True)
        (self.root / 'self/ns/net').symlink_to('client')
        actions = []

        def switch(uri, label):
            actions.append(uri)
            (self.proc / 'task' / label).touch()

        def read(_):
            return {'rss_kib': len(actions) * 1024, 'cpu_ms': 100, 'fds': 1}

        result = soak.measure(Mock(pid=2), read, switch, lambda: actions.append('off'),
                              'private-one', 'private-two', 2, proc_root=self.root)
        self.assertEqual(actions, ['private-one', 'private-two', 'off'] * 2)
        self.assertEqual([s['phase'] for s in result['samples']], ['idle'] + ['vision', 'xhttp', 'idle'] * 2)
        self.assertEqual(result['idle_delta'], {'rss_kib': 6144, 'threads': 4, 'fds': 0, 'workers': 0})
        self.assertNotIn('private-', json.dumps(result))

    def test_invalid_cli_and_sni_only_never_run_a_fixture(self):
        with patch.object(lab.subprocess, 'run') as run, contextlib.redirect_stderr(io.StringIO()):
            for args in (['0'], ['-1'], ['1.5'], ['1', '--sni-only']):
                with self.subTest(args=args), self.assertRaises(SystemExit) as error:
                    lab.main(['--soak-cycles', *args])
                self.assertEqual(error.exception.code, 2)
            run.assert_not_called()

    def test_wrapper_forwards_both_measurements_with_their_own_timeouts(self):
        with patch.object(lab.sys, 'platform', 'linux'), patch.object(lab, 'XRAY', Mock()), \
                patch.object(lab.os, 'readlink', return_value='host'), patch.object(lab.subprocess, 'run') as run:
            lab.main(['--switch-cycles', '1'])
            base = run.call_args.kwargs['timeout']
            lab.main(['--switch-cycles', '1', '--soak-cycles', '3'])
            command = run.call_args.args[0]
            self.assertIn('--mount-proc', command)
            self.assertEqual(command[-5:], ['--isolated', '--switch-cycles', '1', '--soak-cycles', '3'])
            self.assertGreater(run.call_args.kwargs['timeout'], base)
            with patch.object(lab, 'isolated') as isolated:
                lab.main(command[-5:])
                isolated.assert_called_once_with(1, None, False, 3, ())

    def test_game_sets_reach_the_private_namespace_with_the_selected_cache(self):
        games = ['riot', 'xbox', 'playstation']
        with patch.object(lab.sys, 'platform', 'linux'), patch.object(lab, 'XRAY', Mock()), \
                patch.object(lab.os, 'readlink', return_value='host'), patch.object(lab.subprocess, 'run') as run:
            with contextlib.redirect_stderr(io.StringIO()), self.assertRaises(SystemExit) as error:
                lab.main(['--game-geosite', *games])
            self.assertEqual(error.exception.code, 2)
            run.assert_not_called()
            lab.main(['--geo-dir', str(self.root)])
            base = run.call_args.kwargs['timeout']
            lab.main(['--geo-dir', str(self.root), '--game-geosite', *games])
            command = run.call_args.args[0]
            self.assertIn('--net', command)
            self.assertGreater(run.call_args.kwargs['timeout'], base)
            with patch.object(lab, 'isolated') as isolated:
                lab.main(command[command.index('--isolated'):])
                isolated.assert_called_once_with(0, self.root.resolve(), False, 0, games)


if __name__ == '__main__':
    unittest.main()
