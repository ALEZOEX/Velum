"""Keep HTTPS fixtures on disposable guests and out of downloadable packages."""
import json
import os
from pathlib import Path
import runpy
import subprocess
import unittest
from unittest.mock import patch


ROOT = Path(__file__).resolve().parents[2]
ARCHIVE = ROOT / 'scripts/test-android-archive-ci.sh'


class SubscriptionDispatchTests(unittest.TestCase):
    def test_local_shell_refuses_before_creating_an_avd_or_calling_adb(self):
        run = subprocess.run(['bash', str(ARCHIVE)], cwd=ROOT, timeout=5,
                             env={'PATH': os.defpath, 'VELUM_AVD_SCENARIO': 'subscription-card'},
                             capture_output=True, text=True)
        self.assertEqual(run.returncode, 2)
        self.assertIn('Requires the hosted', run.stderr)

    def test_hosted_flag_is_not_authorization(self):
        prep = runpy.run_path(str(ROOT / 'scripts/test-android-prepare-ci.py'))
        for key in prep['HOSTED']:
            with self.subTest(key=key), patch.dict(os.environ, prep['HOSTED'], clear=True), \
                    patch('subprocess.Popen', side_effect=AssertionError('Do not touch adb')):
                del os.environ[key]
                with self.assertRaisesRegex(prep['LAB']['Failure'], 'hosted'):
                    prep['guard'](disposable_local=False)

    def test_lab_entrypoint_is_confined_to_a_non_uploading_guest_job(self):
        workflow = (ROOT / '.github/workflows/android.yml').read_text(encoding='utf-8')
        build, guest = workflow.split('\n  guest:\n')
        self.assertNotIn('lab_subscription.dart', build)
        self.assertIn('needs: debug', guest)
        self.assertIn("if: github.event_name == 'workflow_dispatch' && inputs.avd", guest)
        self.assertIn('flutter build apk --debug', guest)
        self.assertIn('-t lib/lab_subscription.dart', guest)
        self.assertNotIn('upload-artifact', guest)
        self.assertNotIn('contents: write', workflow)
        self.assertNotIn('secrets.', guest)
        script = ARCHIVE.read_text(encoding='utf-8')
        self.assertIn('avd-$scenario', guest)
        self.assertIn('avd-$scenario', script)
        for scenario in ('retry', 'card', 'batch', 'live', 'geo'):
            self.assertIn('subscription-' + scenario, guest)
            self.assertIn('subscription-' + scenario, script)

    def test_guest_display_is_software_only_and_created_after_isolation(self):
        body = ARCHIVE.read_text(encoding='utf-8')
        namespace, display = body.split('Xvfb "$DISPLAY"', 1)
        self.assertIn('test "$HOST_NET" !=', namespace)
        self.assertIn('mount --make-rprivate /', namespace)
        self.assertIn('tmpfs /tmp', namespace)
        self.assertIn('LIBGL_ALWAYS_SOFTWARE=1 GALLIUM_DRIVER=llvmpipe', namespace)
        self.assertIn('-nolisten tcp', display)
        self.assertIn("grep 'OpenGL renderer string: llvmpipe'", display)
        self.assertLess(display.index('glxinfo -B'), display.index('adb start-server'))

    def test_subscription_matrix_does_not_reuse_runner_across_avds(self):
        workflow = (ROOT / '.github/workflows/android.yml').read_text(encoding='utf-8')
        guest = workflow.split('\n  guest:\n')[1]
        selection = guest.split("inputs.scenario == 'subscriptions' && '", 1)[1].split("'", 1)[0]
        scenarios = ['subscription-' + s for s in ('retry', 'card', 'batch', 'live', 'geo')]
        self.assertCountEqual(json.loads(selection), scenarios)
        self.assertIn('fail-fast: false', guest)
        self.assertIn('VELUM_AVD_SCENARIO: ${{ matrix.scenario }}', guest)
        self.assertNotIn('for scenario in', guest)
        self.assertEqual(guest.count('bash scripts/test-android-archive-ci.sh'), 1)
        self.assertNotIn('continue-on-error', guest)


if __name__ == '__main__':
    unittest.main()
