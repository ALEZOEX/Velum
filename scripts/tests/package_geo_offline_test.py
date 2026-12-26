import hashlib
import json
from pathlib import Path
import runpy
import tempfile
import unittest
from unittest.mock import patch
import zipfile


GEO = runpy.run_path(str(Path(__file__).resolve().parents[1] / 'package-geo-offline.py'))
package = GEO['package']


class OfflineGeoTest(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        directory = Path(temp.name)
        self.bundle = directory / 'private-input.json'
        self.license = directory / 'local-license'
        self.output = directory / 'archive.zip'
        self.license.write_bytes(b'fixture license')
        revision, pins = GEO['catalog']()
        self.assertEqual(len(pins), 45)
        self.items = ['velum-geo-v1', *(json.dumps([name]) + '\n' for name in pins)]
        for name, item in zip(pins, self.items[1:]):
            pins[name] = hashlib.sha256(item.encode()).hexdigest()
        self.bundle.write_bytes(self.encode(self.items))
        overrides = patch.dict(package.__globals__, {
            'catalog': lambda: (revision, pins),
            'LICENSE_SHA': hashlib.sha256(self.license.read_bytes()).hexdigest(),
        })
        overrides.start()
        self.addCleanup(overrides.stop)

    @staticmethod
    def encode(items):
        return json.dumps(items, separators=(',', ':')).encode()

    def test_reproducible_complete_and_no_overwrite(self):
        package(self.bundle, self.license, self.output)
        second = self.output.with_name('second.zip')
        package(self.bundle, self.license, second)
        self.assertEqual(self.output.read_bytes(), second.read_bytes())
        with zipfile.ZipFile(second) as archive:
            names = archive.namelist()
            self.assertEqual(names, sorted(set(names)))
            self.assertEqual(archive.read('velum-geo-bundle.json'), self.bundle.read_bytes())
            self.assertEqual(archive.read('MetaCubeX-LICENSE.txt'), b'fixture license')
            self.assertEqual(sum(name.endswith('.json') for name in names), 4)
            self.assertIn('docs/examples/routing/README.md', names)
            self.assertIn('docs/help/geo-quickstart-ru.md', names)
            guide = archive.read('docs/help/geo-quickstart-ru.md').decode()
            self.assertIn('(../examples/routing/README.md)', guide)
            self.assertNotIn('(../geodata.md', guide)
            self.assertIn('Отменить выбор', guide)
            self.assertLess(archive.getinfo('velum-geo-bundle.json').compress_size, len(self.bundle.read_bytes()))
            self.assertIn('LICENSE', names)
            self.assertIn('NOTICE', names)
            self.assertNotIn(str(second.parent).encode(), second.read_bytes())
            expected = ''.join(f'{hashlib.sha256(archive.read(name)).hexdigest()}  {name}\n'
                               for name in names if name != 'SHA256SUMS')
            self.assertEqual(archive.read('SHA256SUMS').decode(), expected)
        self.output.write_bytes(b'keep')
        with self.assertRaises(FileExistsError):
            package(self.bundle, self.license, self.output)
        self.assertEqual(self.output.read_bytes(), b'keep')

    def test_invalid_export_never_published(self):
        items = self.items
        for raw in (b'private', b' ' + self.bundle.read_bytes(), b' ' * (2**21 + 1),
                    self.encode(items[:-1]), self.encode(['wrong', *items[1:]]),
                    self.encode([*items[:-1], items[1]]), self.encode([*items[:-1], 'private']),
                    self.encode([items[0], items[2], items[1], *items[3:]])):
            with self.subTest(size=len(raw)), self.assertRaises(ValueError):
                self.bundle.write_bytes(raw)
                package(self.bundle, self.license, self.output)
            self.assertFalse(self.output.exists())

    def test_invalid_profiles_never_published(self):
        for name in GEO['PROFILES']:
            original = json.loads(GEO['offline_file'](name))['rules']
            for change in ({'value': 'unknown'}, {'value': 'steam'}, {'action': 'direct'}, None):
                profile = json.loads(GEO['offline_file'](name))
                if change is None:
                    profile['rules'].pop(0)
                else:
                    profile['rules'][0].update(change)
                if profile['rules'] == original:
                    continue

                def modified_file(path):
                    return self.encode(profile) if path == name else GEO['offline_file'](path)

                with self.subTest(name=name, change=change), patch.dict(
                    package.__globals__, {'offline_file': modified_file}
                ):
                    with self.assertRaisesRegex(ValueError, name):
                        package(self.bundle, self.license, self.output)
                    self.assertFalse(self.output.exists())

    def test_rules_cannot_be_shadowed_or_augmented(self):
        name = next(iter(GEO['PROFILES']))
        original = GEO['offline_file'](name)
        for extra in (b'"rules":[]', b'"exclusions":["example.invalid"]', b'"name":""'):
            def modified_file(path):
                return b'{' + extra + b',' + original[1:] if path == name else GEO['offline_file'](path)

            with self.subTest(extra=extra), patch.dict(
                package.__globals__, {'offline_file': modified_file}
            ), self.assertRaises(ValueError):
                package(self.bundle, self.license, self.output)
            self.assertFalse(self.output.exists())

    def test_missing_profile_dependency(self):
        _, pins = GEO['catalog']()
        index = list(pins).index('geosite:riot')
        pins['geosite:other'] = pins.pop('geosite:riot')
        self.items.append(self.items.pop(index + 1))
        self.bundle.write_bytes(self.encode(self.items))
        with self.assertRaisesRegex(ValueError, 'geosite:riot'):
            package(self.bundle, self.license, self.output)
        self.assertFalse(self.output.exists())

    def test_untrusted_license(self):
        self.license.write_bytes(b'private')
        with self.assertRaisesRegex(ValueError, 'license'):
            package(self.bundle, self.license, self.output)
        self.assertFalse(self.output.exists())


if __name__ == '__main__':
    unittest.main()
