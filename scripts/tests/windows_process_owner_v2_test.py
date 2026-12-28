"""Offline release-candidate checks. Never download modules or run Go."""
from contextlib import redirect_stderr
import io
from pathlib import Path
import runpy
import tempfile
import unittest
from unittest import mock

BUILD = runpy.run_path(str(Path(__file__).resolve().parents[1] / 'build-desktop-core.py'))
MAIN = BUILD['main']
V2 = '--windows-process-owner-v2'
TAGS = BUILD['TAGS'] + ',velum_process_owner_v2'


class WindowsProcessOwnerV2Test(unittest.TestCase):
    def test_only_explicit_non_lab_windows_mode_before_download(self):
        for args in (['linux', V2], ['windows', V2[:-1]], ['windows', V2, '--windows-udp-lease'],
                     ['windows', V2, '--windows-owner-lab', '--output', 'sing-box-owner-lab.exe'],
                     ['windows', V2, '--wfp-lab', '--output', 'sing-box-wfp-lab.exe']):
            with self.subTest(args=args), mock.patch('sys.argv', ['build', '--target', *args]), \
                    mock.patch.dict(MAIN.__globals__, verified_copy=mock.Mock()) as env, redirect_stderr(io.StringIO()):
                with self.assertRaises(SystemExit) as failure:
                    MAIN()
                self.assertEqual(failure.exception.code, 2)
                env['verified_copy'].assert_not_called()

    def test_release_and_native_regressions_use_the_same_adapters(self):
        for host, test in (('nt', False), ('posix', False), ('nt', True)):
            with self.subTest(host=host, test=test), tempfile.TemporaryDirectory() as tmp:
                box = Path(tmp)
                output = str(box / 'sing-box.exe')
                argv = ['build', '--target', 'windows', V2] + (['--test'] if test else ['--output', output])
                with mock.patch('sys.argv', argv), mock.patch.dict(
                        MAIN.__globals__, verified_copy=mock.Mock(return_value=box), DNS=mock.MagicMock(),
                        windows_owner_adapter=mock.Mock(), patched_module=mock.Mock(return_value=box),
                        apply_udp_patch=mock.Mock(), os=mock.Mock(name='host')) as env, \
                        mock.patch('shutil.copyfile') as copy, mock.patch('subprocess.run') as run, \
                        mock.patch('builtins.print'):
                    env['os'].name = host
                    MAIN()
                    env['windows_owner_adapter'].assert_called_once_with(box, tests=True)
                    env['apply_udp_patch'].assert_called_once_with(
                        box, BUILD['ROOT'] / 'patches/sing-box-1.12.12-udp-lease.patch')
                    for filename in ('udp_lease_windows.go', 'udp_lease_windows_test.go'):
                        copy.assert_any_call(BUILD['ROOT'] / 'patches' / filename, box / 'common/process' / filename)
                    replacements = [(c.args[2]['MODULE'], c.args[2]['VERSION'], *c.args[3:])
                                    for c in env['patched_module'].call_args_list]
                    self.assertEqual(replacements, [
                        (BUILD['WG']['MODULE'], BUILD['WG']['VERSION'], 'velum-wireguard-go', 'patch_wireguard'),
                        ('github.com/sagernet/sing', 'v0.7.13', 'velum-win-owner2', 'patch_udp_cache')])
                    commands = [c.args[0] for c in run.call_args_list]
                    self.assertTrue(all(c.kwargs['check'] for c in run.call_args_list))
                    if not test:
                        build = commands.pop()
                        self.assertEqual(build[:2], ['go', 'build'])
                        self.assertEqual(build[build.index('-o') + 1], output)
                        self.assertEqual(build[build.index('-tags') + 1], TAGS)
                    if host == 'nt':
                        owner = commands.pop()
                        self.assertEqual(owner[:2], ['go', 'test'])
                        self.assertEqual(owner[-3:], ['-run', '^TestVelumWindowsOwner', './common/process'])
                        self.assertEqual(owner[owner.index('-tags') + 1], TAGS)
                    self.assertEqual([cmd[:2] for cmd in commands], [['go', 'test']] * (2 if test else 0))


if __name__ == '__main__':
    unittest.main()
