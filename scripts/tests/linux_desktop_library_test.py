import json
from pathlib import Path
import runpy
import tempfile
import unittest
from urllib.parse import urlsplit


fixture = runpy.run_path(str(Path(__file__).parents[1] / 'testdata/linux-desktop-library.py'))
seed = fixture['seed']
matches = fixture['matches']


class DesktopLibraryTest(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.path = Path(directory.name) / 'velum/profiles.json'
        seed(self.path)
        self.data = json.loads(self.path.read_text())

    def test_xray_paste_has_independent_tcp_and_xhttp_endpoints(self):
        rows = json.loads(fixture['xray_feed']())
        self.assertEqual(len(rows), 194)
        endpoints = {r['settings']['address'] for r in rows}
        self.assertEqual(len(endpoints), 194)
        self.assertTrue(all(host.endswith('.invalid') for host in endpoints))
        self.assertEqual({r['streamSettings']['network'] for r in rows}, {'tcp', 'xhttp'})

    def test_isolated_sources(self):
        self.assertTrue(matches(self.path, 'Atlas 001'))
        self.assertEqual(self.path.stat().st_mode & 0o777, 0o600)
        rows = self.data['profiles']
        self.assertEqual(len(rows), 194)
        self.assertEqual(len({row['uri'] for row in rows}), 194)
        links = [urlsplit(row['uri']) for row in rows]
        self.assertEqual({link.scheme for link in links}, {'vless', 'trojan', 'socks5'})
        self.assertTrue(all(link.hostname.endswith('.invalid') for link in links))
        sources = self.data['subscriptions']
        self.assertEqual({row['subscriptionId'] for row in rows}, {s['id'] for s in sources})
        self.assertTrue(all(not s['autoUpdate'] for s in sources))
        self.assertEqual(sources[1]['importFormat'], 'xray')
        self.assertFalse(self.data['settings']['autoConnect'])

    def test_selection_after_rewrite(self):
        for index in (6, 7):
            self.data['selected'] = index
            self.data['subscriptions'][1]['intervalMinutes'] = 360
            self.path.write_text(json.dumps(self.data))
            self.assertTrue(matches(self.path, f'Boreal {index - 5:03}'))
            self.assertFalse(matches(self.path, 'Atlas 001'))
        self.data['profiles'][-1]['subscriptionId'] = 'missing'
        self.path.write_text(json.dumps(self.data))
        self.assertFalse(matches(self.path, 'Boreal 002'))

    def test_seed_only_over_empty_library(self):
        original = self.path.read_bytes()
        with self.assertRaises(ValueError):
            seed(self.path)
        self.assertEqual(self.path.read_bytes(), original)
        self.path.write_text('{"profiles":[],"subscriptions":[]}')
        seed(self.path)
        self.assertEqual(self.path.read_bytes(), original)

    def test_incomplete_or_invalid_save(self):
        self.path.write_text('{')
        self.assertFalse(matches(self.path, 'Atlas 001'))
        for index in (-1, 194, False):
            self.data['selected'] = index
            self.path.write_text(json.dumps(self.data))
            self.assertFalse(matches(self.path, 'Atlas 001'))


if __name__ == '__main__':
    unittest.main()
