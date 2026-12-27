"""The Android preview build and signed upgrade lab must use the same ABI codes."""
from pathlib import Path
import runpy
import unittest


ROOT = Path(__file__).resolve().parents[2]
SCRIPTS = ROOT / 'scripts'


class PreviewVersionTest(unittest.TestCase):
    def test_registered_preview_matches_upgrade_fixture(self):
        release = runpy.run_path(str(SCRIPTS / 'android-preview-version.py'))
        cases = runpy.run_path(str(SCRIPTS / 'test-android-signed-subscription.py'))['CANDIDATES']
        self.assertEqual(release['CANDIDATES'], cases)
        name, code = cases[0]
        self.assertIn(f'version: {name}+{code - 4000}',
                      (ROOT / 'app/pubspec.yaml').read_text().splitlines())
        actual = release['latest'](f'{name}+{code - 4000}')
        self.assertEqual(actual, f'{cases[max(cases)][0]}+{cases[max(cases)][1] - 4000}')

    def test_fail_closed_for_another_release_or_nonmonotonic_code(self):
        release = runpy.run_path(str(SCRIPTS / 'android-preview-version.py'))
        for invalid in ('', '0.1.0-alpha.6+15007', '0.1.0-alpha.7+20000',
                        '0.1.0-alpha.6-preview.8+15007', '0.1.0-alpha.6+20000\n'):
            with self.subTest(version=invalid), self.assertRaises(ValueError):
                release['latest'](invalid)
        for name, code in [('0.1.0-alpha.6-preview.3', 19000), ('wrong-name', 19002),
                           ('0.1.0-alpha.6-preview.3', 24000)]:
            with self.subTest(name=name, code=code), self.assertRaises(ValueError):
                release['latest']('0.1.0-alpha.6+20000', {
                    0: ('0.1.0-alpha.6', 24000),
                    1: ('0.1.0-alpha.6-preview.1', 19000),
                    2: ('0.1.0-alpha.6-preview.2', 19001),
                    3: (name, code),
                })

    def test_preview_remains_an_unsigned_opt_in(self):
        workflow = (ROOT / '.github/workflows/android.yml').read_text()
        self.assertIn('preview:', workflow)
        self.assertIn('python3 -IB scripts/android-preview-version.py', workflow)
        self.assertIn('velum-android-preview-unsigned', workflow)
        self.assertIn('contents: read', workflow)
        self.assertNotIn('contents: write', workflow)
        self.assertNotIn('gh release', workflow)


if __name__ == '__main__':
    unittest.main()
