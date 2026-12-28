"""Offline checks for isolation of the Windows process lookup candidate."""
from contextlib import redirect_stderr
import io
import os
from pathlib import Path
import runpy
import tempfile
import unittest
from unittest import mock

BUILD = runpy.run_path(str(Path(__file__).resolve().parents[1] / 'build-desktop-core.py'))
MAIN = BUILD['main']


class WindowsOwnerTest(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.box = Path(temp.name)
        self.process = self.box / 'common/process'
        self.process.mkdir(parents=True)
        self.source = self.process / 'searcher_windows.go'
        self.lab = str(self.box / 'sing-box-owner-lab.exe')
        self.release = str(self.box / 'sing-box.exe')

    def test_requires_exclusive_windows_lab_output_before_downloading(self):
        for args in (['linux', '--output', self.lab], ['windows'], ['windows', '--test'],
                     ['windows', '--output', self.release], ['windows', '--wfp-lab', '--output', self.lab]):
            with self.subTest(args=args), mock.patch('sys.argv', ['build', '--windows-owner-lab', '--target', *args]), \
                    mock.patch.dict(MAIN.__globals__, verified_copy=mock.Mock()) as env, redirect_stderr(io.StringIO()):
                with self.assertRaises(SystemExit) as failure:
                    MAIN()
                self.assertEqual(failure.exception.code, 2)
                env['verified_copy'].assert_not_called()

    def test_udp_lease_requires_the_isolated_owner_image(self):
        for args in (['--output', self.release], ['--output', self.lab], ['--wfp-lab', '--output', 'sing-box-wfp-lab.exe']):
            argv = ['build', '--target', 'windows', '--windows-udp-lease', *args]
            with self.subTest(args=args), mock.patch('sys.argv', argv), redirect_stderr(io.StringIO()), \
                    mock.patch.dict(MAIN.__globals__, verified_copy=mock.Mock()) as env:
                with self.assertRaises(SystemExit) as failure:
                    MAIN()
                self.assertEqual(failure.exception.code, 2)
                env['verified_copy'].assert_not_called()

    def test_release_and_lab_are_separate(self):
        for lab, lease in ((False, False), (True, False), (True, True)):
            output = self.lab if lab else self.release
            argv = ['build', '--target', 'windows', '--output', output]
            if lab:
                argv.append('--windows-owner-lab')
            if lease:
                argv.append('--windows-udp-lease')
            adapter = mock.Mock()
            replace = mock.Mock()
            windows = mock.Mock()
            windows.name = 'nt'
            with self.subTest(lab=lab, lease=lease), mock.patch('sys.argv', argv), mock.patch.dict(
                    MAIN.__globals__, verified_copy=mock.Mock(return_value=self.box), DNS=mock.MagicMock(),
                    windows_owner_adapter=adapter, patched_module=replace, os=windows,
                    apply_udp_patch=mock.Mock()), mock.patch('shutil.copyfile') as copy, mock.patch('subprocess.run') as run, \
                    mock.patch('builtins.print'):
                MAIN()
                commands = [call.args[0] for call in run.call_args_list]
                self.assertEqual(len(commands), 2 if lease else 1)
                if lease:
                    self.assertEqual(commands[0][:2], ['go', 'test'])
                    self.assertEqual(commands[0][-2:], ['^TestVelumWindowsOwnerUDP', './common/process'])
                    self.assertTrue(run.call_args_list[0].kwargs['check'])
                else:
                    copy.assert_not_called()
                command = commands[-1]
                self.assertEqual(command[:2], ['go', 'build'])
                self.assertEqual(command[command.index('-o') + 1], output)
                tags = command[command.index('-tags') + 1]
                expected = BUILD['TAGS'] + (',velum_owner_lab' if lab else '')
                self.assertCountEqual(tags.split(','), expected.split(',') + (['velum_udp_lab'] if lease else []))
                names = [c.args[3] for c in replace.call_args_list]
                self.assertEqual(names.count('velum-win-udp2'), int(lease))
                self.assertEqual(adapter.call_args_list, [mock.call(self.box)] if lab else [])
                self.assertEqual('patch_windows_tun' in [c.args[-1] for c in replace.call_args_list], lab)

    def test_windows_test_runs_owner_cases_without_building_an_executable(self):
        adapter = mock.Mock()
        with mock.patch('sys.argv', ['build', '--target', 'windows', '--test']), mock.patch.dict(
                MAIN.__globals__, verified_copy=mock.Mock(return_value=self.box), DNS=mock.MagicMock(),
                windows_owner_adapter=adapter, patched_module=mock.Mock(return_value=self.box)), \
                mock.patch('shutil.copyfile'), mock.patch('subprocess.run') as run:
            MAIN()
            adapter.assert_called_once_with(self.box, tests=True)
            commands = [call.args[0] for call in run.call_args_list]
            self.assertTrue(all(command[:2] == ['go', 'test'] for command in commands))
            self.assertEqual(commands[-1][-2:], ['^TestVelumWindowsOwner', './common/process'])
            self.assertTrue(run.call_args.kwargs['check'])

    def test_unreviewed_searcher_is_left_untouched(self):
        self.source.write_bytes(b'package process\n')
        with self.assertRaisesRegex(SystemExit, 'pinned sing-box'):
            BUILD['windows_owner_adapter'](self.box)
        self.assertEqual(self.source.read_bytes(), b'package process\n')
        self.assertEqual(list(self.process.iterdir()), [self.source])

    def test_cached_searcher_and_synthetic_regressions_are_staged_together(self):
        cache = Path(os.environ.get('GOMODCACHE') or Path.home() / 'go/pkg/mod')
        original = cache / (BUILD['BOX'] + '@' + BUILD['VERSION']) / 'common/process/searcher_windows.go'
        if not original.is_file():
            self.skipTest('Pinned sing-box unavailable offline')
        data = original.read_bytes()
        self.source.write_bytes(data)
        BUILD['windows_owner_adapter'](self.box, tests=True)
        patched = self.source.read_bytes()
        self.assertIn(b'return findSocketProcess(ctx, network, source, destination)', patched)
        self.assertNotIn(b'winiphlpapi.FindPid', patched)
        self.assertNotIn(b'getProcessPath', patched)
        self.assertEqual(original.read_bytes(), data)
        tests = sorted(self.process.glob('*_windows_test.go'))
        self.assertTrue(tests)
        for test in tests:
            self.assertIn(b'func TestVelumWindowsOwner', test.read_bytes())


if __name__ == '__main__':
    unittest.main()
