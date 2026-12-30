"""Offline checks for dispatch, artifact validation and the Polkit VM arguments."""
import hashlib
import json
from pathlib import Path
import re
import runpy
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]
WORKFLOW = (ROOT / '.github/workflows/build.yml').read_text()
SCRIPT = (ROOT / 'scripts/test-linux-archive-ci.sh').read_text()
JOB = WORKFLOW.split('\n  linux-package-runtime:\n')[1].split('\n  windows-package-runtime:')[0]


class PolkitCITest(unittest.TestCase):
    def test_manual_case_and_recovery_suite_both_require_polkit(self):
        choices = WORKFLOW.split('      linux_vm:\n')[1].split('      linux_preview:')[0]
        self.assertRegex(choices, r'options: \[.*\bpolkit\b.*\]')
        self.assertIn("default: 'off'", choices)
        self.assertIn("github.event_name == 'workflow_dispatch' && !inputs.publish", JOB)
        self.assertIn('needs: desktop', JOB)
        self.assertNotIn('continue-on-error', JOB)
        cases = re.findall(r"inputs.linux_vm == '([^']+)' && '(\[[^']+\])'", JOB)
        matrix = {key: json.loads(value) for key, value in cases}
        self.assertEqual(matrix['polkit'], ['polkit'])
        self.assertIn('guard-polkit', choices)
        self.assertEqual(matrix['guard-polkit'], ['guard-polkit'])
        self.assertIn('if [[ $mode == guard-polkit ]]; then\n    options+=(--guard-polkit --polkit-debs "$work/polkit")\nelif [[ $mode != guard ]]; then', SCRIPT)
        self.assertEqual(matrix['process-routing'], ['process-routing'])
        self.assertIn('dns-containment', choices)
        self.assertEqual(matrix['dns-containment'], ['dns-containment'])
        self.assertIn('elif [[ $mode == dns-containment ]]; then\n    options+=(--dns-containment-matrix)', SCRIPT)
        self.assertCountEqual(matrix['recovery-suite'],
                              ['guard', 'guard-polkit', 'resolved', 'split-recovery', 'dns-containment',
                               'boot', 'polkit', 'process-routing'])

    def test_service_process_routing_uses_downloaded_archive(self):
        prefix, scenario = SCRIPT.split('if [[ $mode == process-routing ]]; then')
        self.assertIn('sha512sum -c -', prefix)
        scenario = scenario.split('\nfi\n')[0]
        self.assertIn('--gui-package "dist/$archive" --log "$work/guest.log" || status=$?\n    check_image', scenario)
        self.assertIn('exit "$status"', scenario)
        self.assertNotIn('sudo', scenario)

    def test_controller_uses_project_sdk_and_current_build(self):
        self.assertRegex(WORKFLOW, r"FLUTTER_VERSION: '[0-9]+\.[0-9]+\.[0-9]+'")
        self.assertIn('persist-credentials: false', JOB)
        self.assertIn('name: desktop-linux\n          path: dist', JOB)
        self.assertNotIn('run-id:', JOB)
        self.assertNotIn('upload-artifact', JOB)
        steps = JOB.split('      - name: ')
        for command in ["python3 -IB -m unittest discover -s scripts/tests -p 'linux_polkit*_test.py'",
                        'uses: subosito/flutter-action@v2']:
            step, = [item for item in steps if command in item]
            self.assertIn("if: matrix.case == 'polkit'", step)
            self.assertIn("matrix.case == 'guard-polkit'", step)
            self.assertLess(JOB.index(command), JOB.index('bash scripts/test-linux-archive-ci.sh "${{ matrix.case }}"'))
            if command.startswith('uses:'):
                self.assertIn("if: matrix.case == 'polkit' || matrix.case == 'process-routing'", step)
                self.assertIn('flutter-version: ${{ env.FLUTTER_VERSION }}', step)
                self.assertIn('channel: stable', step)

    def test_archive_checksum_binds_filename_and_bytes_before_download(self):
        gate = '(cd dist && sha256sum "$archive" | cmp - "$archive.sha256")'
        self.assertLess(SCRIPT.index(gate), SCRIPT.index('fetch "https://'))
        with tempfile.TemporaryDirectory() as root:
            dist = Path(root) / 'dist'
            dist.mkdir()
            archive = dist / 'velum-linux-x64.tar.gz'
            archive.write_bytes(b'package')
            digest = hashlib.sha256(archive.read_bytes()).hexdigest()
            for checksum, name, accepted in [(digest, archive.name, True), (digest, 'other', False),
                                              ('0' * 64, archive.name, False)]:
                (dist / (archive.name + '.sha256')).write_text(f'{checksum}  {name}\n')
                process = subprocess.run(['/bin/bash', '-c', gate], cwd=root, env={'archive': archive.name},
                                         capture_output=True, timeout=5)
                self.assertEqual(process.returncode == 0, accepted)

    def test_pinned_debian_package_and_strict_update_mode(self):
        wrapper = runpy.run_path(str(ROOT / 'scripts/test-linux-systemd-vm.py'))
        self.assertEqual(wrapper['POLKIT_DEBS']['pkexec'],
                         '04e7b9595d8e96ac6bd64b3f92cce00fdd3ae5546b3adf86d30b1b3b1b801314')
        prefix, scenario = SCRIPT.split('if [[ $mode == polkit ]]; then')
        self.assertIn('|polkit|', prefix)
        self.assertIn('pool=https://deb.debian.org/debian/pool/main', prefix)
        self.assertIn('sha512sum -c -', prefix)
        scenario = scenario.split('\nfi\n')[0]
        shared = prefix.split('if [[ $mode == polkit || $mode == guard-polkit ]]; then')[1].split('\nfi\n')[0]
        self.assertIn('fetch "$pool/p/policykit-1/pkexec_126-2_amd64.deb" "$work/polkit/pkexec.deb"', shared)
        self.assertIn('--polkit-package "dist/$archive" --polkit-debs "$work/polkit" --polkit-update', scenario)
        self.assertIn('|| status=$?\n    check_image', scenario)
        self.assertIn('exit "$status"', scenario)
        self.assertNotIn('sudo', scenario)


if __name__ == '__main__':
    unittest.main()
