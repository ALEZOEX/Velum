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
        for scenario in ('retry', 'card', 'home', 'batch', 'expanded', 'management', 'live', 'geo', 'geo-auto'):
            self.assertIn('subscription-' + scenario, guest)
            self.assertIn('subscription-' + scenario, script)

    def test_subscription_guests_restore_only_the_exact_gradle_cache(self):
        workflow = (ROOT / '.github/workflows/android.yml').read_text(encoding='utf-8')
        build, guest = workflow.split('\n  guest:\n')
        self.assertNotIn('actions/cache@', guest)
        self.assertNotIn('actions/cache/save@', guest)
        self.assertEqual(guest.count('actions/cache/restore@v4'), 1)
        restore = guest.split('actions/cache/restore@v4\n')[1].split('\n      - ', 1)[0]
        self.assertIn("if: startsWith(matrix.scenario, 'subscription-')", restore)
        self.assertNotIn('restore-keys:', restore)
        key = next(line for line in build.splitlines() if 'key: setup-java-' in line)
        self.assertIn(key, restore.splitlines())
        self.assertIn(restore.split('          path:')[1].split(key)[0], build)
        self.assertLess(guest.index('actions/cache/restore@'), guest.index('flutter build apk'))

    def test_native_lab_trust_is_only_built_and_used_by_the_private_geo_guest(self):
        workflow = (ROOT / '.github/workflows/android.yml').read_text(encoding='utf-8')
        build, guest = workflow.split('\n  guest:\n')
        for lab in ('build-android-geo-lab.py', '-overlay=', 'velum-geo-lab.pem'):
            self.assertNotIn(lab, build)
            self.assertEqual(guest.count(lab), 1)
        stage = guest.split('python3 -IB scripts/build-android-geo-lab.py', 1)[0].rsplit('- name:', 1)[1]
        self.assertIn("if: matrix.scenario == 'subscription-geo-auto'", stage)
        self.assertIn('if [[ "$SCENARIO" == subscription-geo-auto ]]; then', guest)
        self.assertIn('cp "$RUNNER_TEMP/geo-lab/$dir/libvelum.so"', guest)
        self.assertIn('unzip -p dist/velum-android-debug.apk', guest)
        script = ARCHIVE.read_text(encoding='utf-8')
        self.assertIn('subscription-geo-auto)\n            python3 -uIB scripts/test-android-geo-auto.py', script)
        self.assertIn('subscription-management)\n            python3 -uIB scripts/test-android-provider-management.py', script)
        self.assertIn('subscription-geo)\n            python3 -uIB scripts/test-android-geo-retry.py', script)
        self.assertIn('ip -4 route add local 198.51.100.27/32 dev lo', script.split('mount --make-rprivate /')[1])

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
        scenarios = ['subscription-' + s for s in ('retry', 'card', 'home', 'batch', 'expanded', 'management', 'live', 'geo', 'geo-auto')]
        self.assertCountEqual(json.loads(selection), scenarios)
        # A matrix entry also needs to pass the guard before avdmanager starts.
        guard = guest.split('case "$scenario" in', 1)[1].split('esac', 1)[0]
        accepted = [item for line in guard.splitlines() if line.strip().endswith(') ;;')
                    for item in line.strip().removesuffix(') ;;').split('|')
                    if item.startswith('subscription-')]
        self.assertCountEqual(accepted, scenarios)
        self.assertIn('*) exit 2 ;;', guard)
        self.assertIn('subscription-expanded', workflow.split('options: [', 1)[1].split(']', 1)[0].split(', '))
        self.assertIn('subscription-expanded)\n            python3 -uIB scripts/test-android-expanded-xray.py',
                      ARCHIVE.read_text())
        self.assertIn('subscription-home', workflow.split('options: [', 1)[1].split(']', 1)[0].split(', '))
        dispatch = ARCHIVE.read_text().split('        subscription-home)\n', 1)[1].split(';;', 1)[0]
        self.assertEqual(dispatch.strip(), 'python3 -uIB scripts/test-android-home-actions.py "${args[@]}"')
        self.assertIn('fail-fast: false', guest)
        self.assertIn('VELUM_AVD_SCENARIO: ${{ matrix.scenario }}', guest)
        self.assertNotIn('for scenario in', guest)
        self.assertEqual(guest.count('bash scripts/test-android-archive-ci.sh'), 1)
        self.assertNotIn('continue-on-error', guest)


if __name__ == '__main__':
    unittest.main()
