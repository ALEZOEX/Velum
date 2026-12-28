"""Offline checks for the disposable Geo source overlay."""
import json
from pathlib import Path
import runpy
import shutil
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[2]
lab = runpy.run_path(str(ROOT / 'scripts/build-android-geo-lab.py'))


class GeoLabTest(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.package = self.root / 'daemon/geodata'
        self.package.mkdir(parents=True)
        for name in ('catalog.go', 'store.go'):
            shutil.copyfile(ROOT / 'daemon/geodata' / name, self.package / name)

    def test_exact_overlay(self):
        manifest = lab['overlay'](self.root)
        self.assertEqual(manifest, self.root / 'lab-overlay.json')
        self.assertEqual(json.loads(manifest.read_text()), {'Replace': {
            str(self.package / name): str(self.root / name) for name in ('catalog.go', 'store.go')
        }})
        catalog = (self.root / 'catalog.go').read_text()
        self.assertIn('https://geo.velum.test/MetaCubeX/meta-rules-dat/', catalog)
        self.assertEqual(catalog.replace('geo.velum.test', 'raw.githubusercontent.com'),
                         (self.package / 'catalog.go').read_text())
        client = (self.root / 'store.go').read_text()
        start = client.index('// Only this client')
        end = client.index('func downloadClient()')
        helper = client[start:end]
        for fragment in ('/data/user/0/app.velum/no_backup/velum-geo-lab.pem', 'os.Lstat(path)',
                         'io.LimitReader(file, limit+1)', 'ca.CheckSignatureFrom(ca)', 'x509.NewCertPool()'):
            self.assertIn(fragment, helper)
        self.assertEqual(helper.count('roots.AddCert('), 1)
        self.assertNotIn('InsecureSkipVerify', client)
        self.assertNotIn('SystemCertPool', client)
        original = (client[:start] + client[end:]).replace('\n\t"crypto/x509"\n\t"encoding/pem"', '')
        self.assertIn('RootCAs: geoLabRoots()', original)
        self.assertEqual(original.replace(', RootCAs: geoLabRoots()', ''), (self.package / 'store.go').read_text())

    def test_changed_sources_block_overlay(self):
        for name in ('catalog.go', 'store.go'):
            path = self.package / name
            path.write_bytes(path.read_bytes() + b'\n')
            with self.assertRaisesRegex(ValueError, name):
                lab['overlay'](self.root)
            self.assertFalse((self.root / 'lab-overlay.json').exists())
            shutil.copyfile(ROOT / 'daemon/geodata' / name, path)


if __name__ == '__main__':
    unittest.main()
