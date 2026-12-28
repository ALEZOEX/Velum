"""Offline regression checks for the Linux-only private sing replacement."""
from pathlib import Path
import runpy
import shutil
import subprocess
import tempfile
import unittest
from unittest import mock

BUILD = runpy.run_path(str(Path(__file__).resolve().parents[1] / 'build-desktop-core.py'))


class LinuxUDPLeaseTest(unittest.TestCase):
    def test_pinned_cache_sources_before_patch(self):
        sing = BUILD['SING']
        cache = Path(subprocess.check_output(['go', 'env', 'GOMODCACHE'], text=True).strip())
        original = cache / (sing['MODULE'] + '@' + sing['VERSION']) / 'common/udpnat2'
        self.assertTrue(original.is_dir(), 'Build the pinned Linux core before this offline test')
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            target = root / 'common/udpnat2'
            target.mkdir(parents=True)
            for name in ('conn.go', 'service.go'):
                shutil.copyfile(original / name, target / name)
            for name in ('conn.go', 'service.go'):
                with self.subTest(name=name), mock.patch('subprocess.run') as apply:
                    path = target / name
                    data = path.read_bytes()
                    path.write_bytes(data + b'\n')
                    with self.assertRaisesRegex(SystemExit, 'Review UDP lease'):
                        BUILD['patch_udp_cache'](root)
                    apply.assert_not_called()
                    path.write_bytes(data)
            BUILD['patch_udp_cache'](root)
            self.assertIn('VelumUDPLease', (target / 'service.go').read_text())
            self.assertIn('c.valid()', (target / 'conn.go').read_text())

    def test_unexpected_replacement_rejected(self):
        sing = BUILD['SING']
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            with mock.patch.dict(BUILD['patched_module'].__globals__,
                                 verified_copy=mock.Mock(return_value=root)), \
                    mock.patch('subprocess.run'), \
                    mock.patch('subprocess.check_output', return_value=b'{"Version":"v0.7.13"}'):
                source = dict(sing, patch_udp_cache=mock.Mock())
                with self.assertRaisesRegex(SystemExit, 'replacement not selected'):
                    BUILD['patched_module'](root, {}, source, 'velum-sing-udp2', 'patch_udp_cache')


if __name__ == '__main__':
    unittest.main()
