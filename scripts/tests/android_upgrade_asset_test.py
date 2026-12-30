"""Signed APK staging must not accept arbitrary paths, tags or binaries."""
import hashlib
import json
from pathlib import Path
import runpy
import subprocess
import tempfile
import unittest
from unittest.mock import patch


ROOT = Path(__file__).resolve().parents[2]
fetch = runpy.run_path(str(ROOT / 'scripts/android-upgrade-asset.py'))['fetch']
SHA = hashlib.sha256(b'candidate').hexdigest()


class UpgradeAssetTests(unittest.TestCase):
    def setUp(self):
        self.out = Path(self.enterContext(tempfile.TemporaryDirectory())) / 'out'
        self.command = self.enterContext(patch('subprocess.run', side_effect=self.respond))
        self.enterContext(patch('builtins.print'))

    @staticmethod
    def respond(command, *, stdout, **kwargs):
        stdout.write(b'candidate' if command[0] == 'gh' else b'old')

    def test_request_pins_repo_and_downloads_previous_without_credentials(self):
        fetch(self.out, f'9:123:{SHA}', 'unit')
        current, previous = self.command.call_args_list
        self.assertEqual(current.args[0][-1], 'repos/ALEZOEX/Velum/releases/assets/123')
        self.assertEqual(current.kwargs['env']['GH_TOKEN'], 'unit')
        self.assertNotIn('unit', current.args[0])
        self.assertNotIn('GH_TOKEN', previous.kwargs['env'])
        self.assertEqual(previous.args[0][-1], 'https://github.com/ALEZOEX/Velum/releases/download/'
                         'android-v0.1.0-alpha.6-preview.8/velum-android-x86_64-alpha.6-preview.8.apk')
        self.assertEqual((self.out / 'preview').read_text(), '9')
        self.assertEqual((self.out / 'candidate.apk').read_bytes(), b'candidate')
        with self.assertRaises(FileExistsError):
            fetch(self.out, f'9:123:{SHA}', 'unit')
        self.assertEqual(self.command.call_count, 2)

    def test_beta_uses_the_published_preview12_as_previous(self):
        fetch(self.out, f'13:123:{SHA}', 'unit')
        previous = self.command.call_args_list[1]
        self.assertEqual(previous.args[0][-1], 'https://github.com/ALEZOEX/Velum/releases/download/'
                         'android-v0.1.0-alpha.6-preview.12/velum-android-x86_64-alpha.6-preview.12.apk')
        self.assertEqual((self.out / 'preview').read_text(), '13')

    def test_beta2_uses_the_regular_beta1_tag_without_credentials(self):
        fetch(self.out, f'14:456:{SHA}', 'unit')
        candidate, previous = self.command.call_args_list
        self.assertEqual(candidate.args[0][-1], 'repos/ALEZOEX/Velum/releases/assets/456')
        self.assertEqual(previous.args[0][-1], 'https://github.com/ALEZOEX/Velum/releases/download/'
                         'v0.1.0-beta.1/velum-android-x86_64-beta.1.apk')
        self.assertNotIn('GH_TOKEN', previous.kwargs['env'])
        self.assertEqual((self.out / 'preview').read_text(), '14')

    def test_bad_values_do_not_start_downloads(self):
        for value in ('', f'9:../fake:{SHA}', f'999:1:{SHA}', f'7:1:{SHA}', f'9:0:{SHA}',
                      f'9:1:{SHA}\n', f'9:1:{SHA[:-1]}', f'9:1:{SHA.upper()}'):
            with self.subTest(value=value), self.assertRaises(ValueError):
                fetch(self.out, value, 'unit')
        self.command.assert_not_called()
        self.assertFalse(self.out.exists())

    def test_digest_mismatch_and_unavailable_draft_never_mark_ready(self):
        with self.assertRaisesRegex(ValueError, 'SHA-256'):
            fetch(self.out, '9:123:' + '0' * 64, 'unit')
        self.assertFalse((self.out / 'preview').exists())
        self.command.side_effect = subprocess.CalledProcessError(1, ['gh'])
        other = self.out / 'second'
        with self.assertRaises(subprocess.CalledProcessError):
            fetch(other, f'9:123:{SHA}', 'unit')
        self.assertFalse((other / 'preview').exists())
        self.assertEqual(self.command.call_count, 2)

    def test_archive_only_runs_official_signed_pair(self):
        source = (ROOT / 'scripts/test-android-archive-ci.sh').read_text()
        self.assertIn('test-android-signed-refresh.py --disposable --migration --official', source)
        self.assertNotIn('GH_TOKEN', source)

    def test_named_auto_uses_its_own_signed_guest_and_trusted_pair(self):
        workflow = (ROOT / '.github/workflows/android.yml').read_text()
        scenario = workflow.split('      scenario:\n', 1)[1].split('      upgrade:', 1)[0]
        self.assertIn('signed-auto', scenario.split('options: [', 1)[1].split(']', 1)[0].split(', '))
        for block in ('Prepare stock AOSP', 'Verify one scenario on a fresh isolated Android 14 guest'):
            gate = workflow.split('- name: ' + block, 1)[1].split('esac', 1)[0]
            self.assertRegex(gate, r'\|signed-auto(?:\||\))')
        source = (ROOT / 'scripts/test-android-archive-ci.sh').read_text()
        check = source.split('case "$scenario" in', 1)[1].split('esac', 1)[0]
        self.assertIn('|signed-auto|', check)
        stage = source.split('args=(--preview ', 1)[1]
        branch = stage.split('signed-auto)\n', 1)[1].split(';;', 1)[0]
        self.assertIn('test-android-signed-auto.py --disposable --official --hosted "${args[@]}"', branch)
        self.assertNotIn('SUBSCRIPTION_APK', branch)
        self.assertNotIn('debug.apk', branch)

    def test_signed_routing_uses_two_disposable_guests_and_separate_probe(self):
        workflow = (ROOT / '.github/workflows/android.yml').read_text()
        matrix = workflow.split("inputs.scenario == 'signed-routing' && '", 1)[1].split("'", 1)[0]
        self.assertCountEqual(json.loads(matrix), ['signed-app-modes', 'signed-subscription-apps'])
        source = (ROOT / 'scripts/test-android-archive-ci.sh').read_text()
        lab = source.split('if [[ "$SCENARIO" == signed-app-modes', 1)[1].split('fi\n', 1)[0]
        self.assertIn('android-scope-lab/build.py', lab)
        self.assertIn('-netsim-args "--pcap"', lab)
        branch = source.split('signed-app-modes|signed-subscription-apps)\n', 1)[1].split(';;', 1)[0]
        self.assertIn('scope_capture', branch)
        self.assertIn('--disposable --official --hosted "${args[@]}"', branch)
        self.assertIn('--scope-apk "$LAB/scope-lab.apk" --pcap "$pcap"', branch)
        self.assertNotIn('SUBSCRIPTION_APK', branch)
        self.assertNotIn('debug.apk', branch)

    def test_signed_suite_uses_release_assets_and_never_installs_a_lab_apk(self):
        workflow = (ROOT / '.github/workflows/android.yml').read_text()
        matrix = workflow.split("inputs.scenario == 'signed-suite' && '", 1)[1].split("'", 1)[0]
        self.assertCountEqual(json.loads(matrix), ['signed-upgrade', 'signed-expanded', 'signed-xhttp'])
        self.assertIn("if: startsWith(matrix.scenario, 'signed-')", workflow)
        source = (ROOT / 'scripts/test-android-archive-ci.sh').read_text()
        signed = source.split('if [[ "$SCENARIO" == signed-* ]]; then', 1)[1].split('exit 0', 1)[0]
        self.assertIn('--apk "$UPGRADE_DIR/candidate.apk"', signed)
        self.assertNotIn('SUBSCRIPTION_APK', signed)
        self.assertNotIn('debug.apk', signed)
        self.assertIn('test-android-signed-expanded.py --disposable --official --hosted', signed)
        self.assertIn('graphics+=(-camera-back emulated -camera-front none)', source)
        self.assertLess(source.index('Xvfb "$DISPLAY"'), source.index('graphics+=(-camera-back'))
        self.assertNotIn('webcam', source)
        self.assertIn('test-android-signed-xhttp.py --disposable --official --handoff', signed)
        self.assertLess(signed.index('["prepare_hosted_handoff"]()'),
                        signed.index('run_xhttp_probe scripts/test-android-signed-xhttp.py'))

    def test_signed_device_uses_strict_outage_and_revoke_on_different_guests(self):
        workflow = (ROOT / '.github/workflows/android.yml').read_text()
        matrix = workflow.split("inputs.scenario == 'signed-device' && '", 1)[1].split("'", 1)[0]
        self.assertCountEqual(json.loads(matrix), ['signed-wireguard', 'signed-revoke', 'signed-installer'])
        source = (ROOT / 'scripts/test-android-archive-ci.sh').read_text()
        signed = source.split('if [[ "$SCENARIO" == signed-* ]]; then', 1)[1].split('exit 0', 1)[0]
        wg = signed.split('signed-wireguard)', 1)[1].split(';;', 1)[0]
        self.assertIn('test-android-signed-wireguard.py --disposable --official --hosted', wg)
        self.assertLess(wg.index('["prepare_hosted_handoff"]()'), wg.index('test-android-signed-wireguard.py'))
        self.assertIn('--core "$PWD/bin/sing-box" --outage --require-first-http4', wg)
        self.assertIn('test-android-package-installer.py --disposable --official --hosted', signed)
        self.assertIn('test-android-signed-revoke.py --disposable --official --hosted', signed)
        self.assertNotIn('--disposable-local', signed)

    def test_signed_reliability_uses_distinct_guests_and_isolates_the_direct_sink(self):
        workflow = (ROOT / '.github/workflows/android.yml').read_text()
        matrix = workflow.split("inputs.scenario == 'signed-reliability' && '", 1)[1].split("'", 1)[0]
        self.assertCountEqual(json.loads(matrix), ['signed-geo', 'signed-lockdown'])
        self.assertIn("go run -mod=readonly ./internal/geoexport --bundle --all", workflow)
        source = (ROOT / 'scripts/test-android-archive-ci.sh').read_text()
        setup, isolated = source.split("bash -seu <<'NAMESPACE'", 1)
        self.assertNotIn('route add', setup)
        self.assertLess(isolated.index('test "$HOST_NET" !='),
                        isolated.index('ip -4 route add local 2.16.21.17/32 dev lo'))
        signed = isolated.split('if [[ "$SCENARIO" == signed-* ]]; then', 1)[1].split('exit 0', 1)[0]
        self.assertIn('test-android-signed-geo-traffic.py --disposable --official --hosted', signed)
        self.assertIn('test-android-signed-recovery.py --disposable --official --hosted', signed)
        self.assertIn('--policy lockdown --interval 65', signed)
        self.assertIn('--bundle "$GEO_BUNDLE"', signed)


if __name__ == '__main__':
    unittest.main()
