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
        self.assertEqual(actual, '0.1.0-alpha.6-preview.12+15013')
        self.assertEqual(release['latest'](f'{name}+{code - 4000}', beta=True), '0.1.0-beta.2+30000')
        self.assertEqual(cases[14], ('0.1.0-beta.2', 34000))
        self.assertGreater(cases[14][1] - 2000, cases[13][1])
        self.assertEqual(cases[13], ('0.1.0-beta.1', 29000))

    def test_tag_builds_resolve_both_registered_betas_only(self):
        latest = runpy.run_path(str(SCRIPTS / 'android-preview-version.py'))['latest']
        base = '0.1.0-alpha.6+20000'
        self.assertEqual(latest(base, beta_tag='v0.1.0-beta.1'), '0.1.0-beta.1+25000')
        self.assertEqual(latest(base, beta_tag='v0.1.0-beta.2'), '0.1.0-beta.2+30000')
        for tag in ('', 'v0.1.0-beta.3', 'v0.1.0-beta.02', 'android-v0.1.0-beta.2'):
            with self.subTest(tag=tag), self.assertRaises(ValueError):
                latest(base, beta_tag=tag)

    def test_beta_rejects_mismatched_release_and_registry(self):
        release = runpy.run_path(str(SCRIPTS / 'android-preview-version.py'))
        for invalid in ('0.1.0-alpha.7+20000', '0.1.0-beta.1+25000'):
            with self.assertRaises(ValueError):
                release['latest'](invalid, beta=True)
        for key, entry in [(12, None), (13, None), (13, ('0.1.0-beta.1', 28999)),
                           (13, ('0.1.0-alpha.6-preview.13', 29000)), (14, None),
                           (14, ('0.1.0-beta.1', 34000)), (14, ('0.1.0-beta.2', 31000)),
                           (14, ('0.1.0-beta.2', 34001)), (14, ('0.1.0-alpha.6-preview.14', 34000))]:
            cases = release['CANDIDATES'].copy()
            if entry is None:
                del cases[key]
            else:
                cases[key] = entry
            with self.subTest(key=key, entry=entry), self.assertRaises(ValueError):
                release['latest']('0.1.0-alpha.6+20000', cases, beta=True)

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

    def test_desktop_publication_stays_manual_and_alpha_only(self):
        workflow = (ROOT / '.github/workflows/build.yml').read_text()
        self.assertIn('--beta-tag "$GITHUB_REF_NAME"', workflow)
        self.assertIn(r'^refs/tags/v[0-9]+\.[0-9]+\.[0-9]+-alpha(\.[0-9]+)?$', workflow)
        release = workflow.split('\n  release:\n', 1)[1]
        self.assertIn("if: github.event_name == 'workflow_dispatch' && inputs.publish && "
                      "!inputs.linux_preview && github.ref_type == 'tag'", release)

    def test_preview_remains_an_unsigned_opt_in(self):
        workflow = (ROOT / '.github/workflows/android.yml').read_text()
        self.assertIn('preview:', workflow)
        self.assertIn('beta:', workflow)
        self.assertIn('velum-android-beta-unsigned', workflow)
        self.assertIn('scripts/android-preview-version.py "$version" --beta', workflow)
        self.assertIn('[[ "$GITHUB_REF" == refs/heads/main && "$BUILD_PREVIEW" != true ]]', workflow)
        self.assertIn('python3 -IB scripts/android-preview-version.py', workflow)
        self.assertIn('velum-android-preview-unsigned', workflow)
        self.assertIn('contents: read', workflow)
        self.assertNotIn('contents: write', workflow)
        self.assertNotIn('gh release', workflow)


if __name__ == '__main__':
    unittest.main()
