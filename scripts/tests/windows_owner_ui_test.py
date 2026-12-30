"""Offline gate and receipt checks. Never open a window or invoke PowerShell."""
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parent))
import windows_owner_ui as ui


class OwnerUITest(unittest.TestCase):
    def setUp(self):
        temp = self.enterContext(tempfile.TemporaryDirectory())
        root = Path(temp).resolve()
        self.archive = root / 'velum-package/velum-windows-x64.zip'
        self.archive.parent.mkdir()
        self.archive.write_bytes(b'private archive fixture')
        self.sha = ui.digest(self.archive)
        self.sidecar = self.archive.with_suffix('.zip.sha256')
        self.sidecar.write_text(f'{self.sha}  {self.archive.name}\n', encoding='ascii')
        self.path = root / 'velum-owner-lab.json'
        self.report = dict(commit='revision', run='1', attempt='2', owner_mode='release_candidate',
                           baseline_restored=True, core_sha256='a' * 64, package=dict(
                               archive_sha256=self.sha, core_sha256='a' * 64, stock_core_sha256='b' * 64,
                               candidate_version=2, stock_version=0))
        self.path.write_text(json.dumps(self.report), encoding='utf-8')
        self.enterContext(patch.dict(os.environ, RUNNER_TEMP=temp, SystemRoot=temp,
                                     GITHUB_SHA='revision', GITHUB_RUN_ID='1', GITHUB_RUN_ATTEMPT='2',
                                     VELUM_OWNER_SHA256='a' * 64, VELUM_STOCK_SHA256='b' * 64,
                                     VELUM_OWNER_RELEASE_CANDIDATE='true', VELUM_OWNER_UDP_REUSE='true',
                                     VELUM_OWNER_LEGACY_CACHE='false'))
        self.host = self.enterContext(patch.object(ui.probe, 'check_host'))
        self.enterContext(patch.object(ui.runtime, 'snapshot'))
        self.enterContext(patch.object(ui.runtime, 'check_baseline'))
        self.baseline = self.enterContext(patch.object(ui.runtime, 'wait_for_baseline'))
        self.launch = self.enterContext(patch.object(ui.subprocess, 'run'))
        self.enterContext(patch('builtins.print'))
        self.receipt = b'VELUM_OWNER_UI_ZIP ' + self.sha.encode() + b'\r\n' + ui.SUCCESS + b'\r\n'
        self.launch.return_value = subprocess.CompletedProcess([], 0, self.receipt)

    def test_candidate_step_precedes_only_json_upload(self):
        workflow = (ui.SCRIPT.parents[1] / '.github/workflows/windows-owner-lab.yml').read_text(encoding='utf-8')
        step = workflow.split('run: python -IB scripts/tests/windows_owner_package.py')[1].split(
            '      - name: Verify dual-stack')[0]
        self.assertIn('if: inputs.release_candidate', step)
        self.assertIn('shell: powershell', step)
        self.assertIn('timeout-minutes: 5', step)
        checks = [step.index(f'python -IB scripts/tests/windows_{name}.py') for name in
                  ('ui_fixture_test', 'desktop_ui_test', 'owner_ui_test', 'owner_ui')]
        self.assertEqual(checks, sorted(checks))
        self.assertEqual(step.count('if ($LASTEXITCODE -ne 0)'), 4)
        self.assertEqual(workflow.count('actions/upload-artifact'), 1)
        self.assertLess(workflow.index('windows_owner_ui.py'), workflow.index('actions/upload-artifact'))
        self.assertIn('path: ${{ runner.temp }}/velum-owner-lab.json\n', workflow)
        self.assertNotIn('.zip', workflow.split('actions/upload-artifact')[1])

    def test_only_exact_candidate_job_gets_the_private_path(self):
        source = ui.SCRIPT.read_text(encoding='utf-8-sig')
        gate = source.split('Add-Type')[0]
        owner, regular = gate.split('if ($OwnerCandidate) {')[1].split('} else {')
        for key, value in dict(GITHUB_WORKFLOW='Windows owner lab', GITHUB_JOB='owner-lab',
                               GITHUB_EVENT_NAME='workflow_dispatch', VELUM_OWNER_VM='disposable-hosted',
                               VELUM_OWNER_UDP_REUSE='true', VELUM_OWNER_LEGACY_CACHE='false',
                               VELUM_OWNER_RELEASE_CANDIDATE='true').items():
            self.assertIn(f"$env:{key} -cne '{value}'", owner)
        self.assertIn(r"Join-Path $env:RUNNER_TEMP 'velum-package\velum-windows-x64.zip'", owner)
        self.assertIn("$env:GITHUB_EVENT_NAME -cne 'push'", regular)
        self.assertIn(r'\dist\velum-windows-x64.zip', regular)
        self.assertIn('![Environment]::UserInteractive', gate)
        self.assertIn('SessionId -eq 0', gate)
        ops = ['$digest -cne $env:VELUM_OWNER_UI_SHA256', '[IO.File]::Open($archive',
               'Get-FileHash -InputStream $archiveHandle', '-m zipfile -e', '$archiveHandle.Dispose()',
               '$start.EnvironmentVariables.Clear()', "['VELUM_TOKEN_FILE'] = $token",
               '[Diagnostics.Process]::Start($start)', 'Assert-VelumSelection 50', 'Remove-Item -LiteralPath $dir',
               'VELUM_OWNER_UI_ZIP $digest', ui.SUCCESS.decode()]
        self.assertEqual([source.index(op) for op in ops], sorted(source.index(op) for op in ops))

    def test_requires_matching_run_package_and_clean_baseline(self):
        for bad in [dict(commit='other'), dict(attempt='3'), dict(run='9'), dict(baseline_restored=1),
                    dict(owner_mode='v2'), dict(core_sha256='x'), *[dict(package=self.report['package'] | edit)
                    for edit in (dict(stock_version=False), dict(candidate_version=2.0),
                                 dict(core_sha256='c'), dict(archive_sha256='x'), dict(ui={}))]]:
            with self.subTest(bad=bad), self.assertRaises(RuntimeError):
                ui.verify_package(self.report | bad, self.archive)
        self.sidecar.write_text('other', encoding='ascii')
        with self.assertRaises(RuntimeError):
            ui.run()
        self.launch.assert_not_called()

    def test_no_launch_on_wrong_mode_or_failed_host_check(self):
        self.host.side_effect = RuntimeError('host')
        with patch.dict(os.environ, VELUM_OWNER_RELEASE_CANDIDATE='false'), self.assertRaises(RuntimeError):
            ui.run()
        self.host.assert_not_called()
        with self.assertRaisesRegex(RuntimeError, 'host'):
            ui.run()
        self.launch.assert_not_called()

    def test_success_only_after_clean_exit_and_restoration(self):
        ui.run()
        command = self.launch.call_args.args[0]
        self.assertEqual(command[-4:], ['-File', ui.SCRIPT, '-ConfirmDisposable', '-OwnerCandidate'])
        self.assertEqual(self.launch.call_args.kwargs['env']['VELUM_OWNER_UI_SHA256'], self.sha)
        self.assertEqual(self.host.call_count, 2)
        self.baseline.assert_called_once()
        self.assertEqual(json.loads(self.path.read_bytes()), self.report | {
            'package': self.report['package'] | {
                'ui': dict(archive_sha256=self.sha, selection=[0, 50], clean_exit=True)}})

    def test_rejects_mismatched_duplicate_or_missing_receipts_and_cleanup_failure(self):
        for code, output in [(1, self.receipt), (0, b''), (0, ui.SUCCESS), (0, self.receipt * 2),
                             (0, self.receipt.replace(self.sha.encode(), b'other'))]:
            self.launch.return_value = subprocess.CompletedProcess([], code, output)
            with self.assertRaises(RuntimeError):
                ui.run()
        self.launch.return_value = subprocess.CompletedProcess([], 0, self.receipt)
        self.baseline.side_effect = RuntimeError('baseline')
        with self.assertRaisesRegex(RuntimeError, 'baseline'):
            ui.run()
        self.assertEqual(json.loads(self.path.read_bytes()), self.report)

    def test_no_receipt_if_archive_changes_after_launch(self):
        with patch.object(ui, 'exercise', side_effect=lambda _: self.archive.write_bytes(b'changed')):
            with self.assertRaisesRegex(RuntimeError, 'archive'):
                ui.run()
        self.assertEqual(json.loads(self.path.read_bytes()), self.report)


if __name__ == '__main__':
    unittest.main()
