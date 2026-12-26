"""An upstream change must stop both engine builds before altering DNS code."""
from pathlib import Path
import runpy
import tempfile
import unittest


DNS = runpy.run_path(str(Path(__file__).resolve().parents[1] / 'dns_transport_compat.py'))


class DNSCompatibilityTest(unittest.TestCase):
    def test_upstream_change_is_not_patched(self):
        with tempfile.TemporaryDirectory() as name:
            folder = Path(name)
            source = folder / DNS['SOURCE']
            source.parent.mkdir(parents=True)
            data = b'package transport\n// Unreviewed DNS implementation.\n'
            source.write_bytes(data)
            with self.assertRaisesRegex(SystemExit, 'Review UDP DNS lifecycle'):
                DNS['patch_dns_transport'](folder)
            self.assertEqual(source.read_bytes(), data)


if __name__ == '__main__':
    unittest.main()
