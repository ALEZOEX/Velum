"""Offline checks for the optional Windows firewall lab build."""
from contextlib import redirect_stderr
import io
import os
from pathlib import Path
import runpy
import shutil
import subprocess
import tempfile
import unittest
from unittest import mock


SCRIPTS = Path(__file__).resolve().parents[1]
TUN = runpy.run_path(str(SCRIPTS / 'windows_tun_compat.py'))


class WindowsTunCompatTest(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.module = Path(temporary.name)
        self.source = self.module / TUN['SOURCE']

    def test_source_drift_is_rejected_without_writing(self):
        data = b'package tun\n'
        self.source.write_bytes(data)
        with self.assertRaisesRegex(SystemExit, 'pinned sing-tun'):
            TUN['patch_windows_tun'](self.module)
        self.assertEqual(self.source.read_bytes(), data)

    @unittest.skipUnless(shutil.which('go'), 'Go is unavailable')
    def test_cached_source_keeps_listen_retry_without_firewall_writer(self):
        cache = subprocess.check_output(
            ['go', 'env', 'GOMODCACHE'], cwd=self.module, text=True,
            env=dict(os.environ, GOTOOLCHAIN='local', GOPROXY='off')).strip()
        original = Path(cache) / (TUN['MODULE'] + '@' + TUN['VERSION']) / TUN['SOURCE']
        if not original.is_file():
            self.skipTest('Pinned sing-tun is unavailable offline')
        data = original.read_bytes()
        self.source.write_bytes(data)
        TUN['patch_windows_tun'](self.module)
        patched = self.source.read_bytes()
        self.assertNotIn(b'winfw', patched)
        self.assertIn(b'var _ GVisorTun = (*NativeTun)(nil)', patched)
        self.assertIn(b'func fixWindowsFirewall() error {\n\treturn nil\n}', patched)
        self.assertTrue(patched.endswith(data[data.index(b'func retryableListenError'):]))
        self.assertEqual(original.read_bytes(), data)
        with self.assertRaisesRegex(SystemExit, 'pinned sing-tun'):
            TUN['patch_windows_tun'](self.module)
        self.assertEqual(self.source.read_bytes(), patched)


class WindowsCoreBuildTest(unittest.TestCase):
    def setUp(self):
        self.main = runpy.run_path(str(SCRIPTS / 'build-desktop-core.py'))['main']
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.directory = Path(temporary.name)
        self.lab = str(self.directory / 'sing-box-wfp-lab.exe')
        self.release = str(self.directory / 'sing-box.exe')

    def test_lab_requires_explicit_windows_fixture_output(self):
        for arguments in (['windows'], ['windows', '--test'],
                          ['windows', '--output', self.release], ['linux', '--output', self.lab]):
            with self.subTest(arguments=arguments), mock.patch(
                    'sys.argv', ['build', '--wfp-lab', '--target', *arguments]), redirect_stderr(io.StringIO()):
                with mock.patch.dict(self.main.__globals__, verified_copy=mock.Mock()) as env:
                    with self.assertRaises(SystemExit) as failure:
                        self.main()
                    self.assertEqual(failure.exception.code, 2)
                    env['verified_copy'].assert_not_called()

    def test_only_lab_uses_firewall_patch_and_builds_wintun_with_gvisor(self):
        for output, flags in [(self.lab, ['--wfp-lab']), (self.release, [])]:
            argv = ['build', '--target', 'windows', '--output', output, *flags]
            patch = mock.Mock()
            dns_patch = mock.Mock()
            with self.subTest(output=output), mock.patch('sys.argv', argv), mock.patch.dict(
                    self.main.__globals__, verified_copy=mock.Mock(return_value=self.directory),
                    DNS={'patch_dns_transport': dns_patch},
                    patched_module=patch), mock.patch('subprocess.run') as run, mock.patch('builtins.print'):
                self.main()
                dns_patch.assert_called_once_with(self.directory)
                command, = run.call_args.args
                self.assertIn('with_gvisor', command[command.index('-tags') + 1].split(','))
                self.assertEqual(command[command.index('-o') + 1], output)
                replacements = [call.args[-2:] for call in patch.call_args_list]
                expected = [('velum-wireguard-go', 'patch_wireguard')]
                if flags:
                    expected.append(('velum-wfp-lab-tun', 'patch_windows_tun'))
                self.assertEqual(replacements, expected)


if __name__ == '__main__':
    unittest.main()
