"""Offline checks for the optional Windows firewall lab build."""
import os
from pathlib import Path
import runpy
import shutil
import subprocess
import tempfile
import unittest


TUN = runpy.run_path(str(Path(__file__).resolve().parents[1] / 'windows_tun_compat.py'))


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
        self.assertIn(b'func fixWindowsFirewall() error {\n\treturn nil\n}', patched)
        self.assertTrue(patched.endswith(data[data.index(b'func retryableListenError'):]))
        self.assertEqual(original.read_bytes(), data)
        with self.assertRaisesRegex(SystemExit, 'pinned sing-tun'):
            TUN['patch_windows_tun'](self.module)
        self.assertEqual(self.source.read_bytes(), patched)


if __name__ == '__main__':
    unittest.main()
