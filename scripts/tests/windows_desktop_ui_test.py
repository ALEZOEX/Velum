"""Offline Windows GUI probe contracts. Never launch Velum or load UI Automation."""
import os
import re
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
SCRIPT = ROOT / 'scripts/test-windows-desktop-ui.ps1'
VIEW = ROOT / 'scripts/testdata/WindowsFlutterView.cs'
SOURCE = SCRIPT.read_text(encoding='utf-8-sig')
REVEAL = 'К выбранному серверу (Ctrl+J) — сбросить фильтры'
POWERSHELL = shutil.which('powershell') or shutil.which('pwsh')


class DesktopUiTest(unittest.TestCase):
    def test_probe_uses_checked_archive_before_upload(self):
        workflow = (ROOT / '.github/workflows/build.yml').read_text(encoding='utf-8')
        desktop = workflow.split('  desktop:\n')[1].split('  linux-package-runtime:')[0]
        self.assertLess(desktop.index('sha256sum -c'), desktop.index('windows_ui_fixture_test.py'))
        self.assertLess(desktop.index('windows_ui_fixture_test.py'), desktop.index('windows_desktop_ui_test.py'))
        probe = desktop.index('test-windows-desktop-ui.ps1 -ConfirmDisposable')
        self.assertLess(desktop.index('windows_desktop_ui_test.py'), probe)
        self.assertLess(probe, desktop.index('actions/upload-artifact'))
        self.assertIn(r'\dist\velum-windows-x64.zip', SOURCE)
        self.assertNotIn(r'app\build', SOURCE)
        operations = ['Get-FileHash -LiteralPath $archive', 'ReadAllText("$archive.sha256")',
                      'python -IB -m zipfile -e $archive $release', "$exe = Join-Path $release 'velum.exe'",
                      '[Diagnostics.ProcessStartInfo]::new($exe)', '[Diagnostics.Process]::Start($start)']
        indices = [SOURCE.index(op) for op in operations]
        self.assertEqual(indices, sorted(indices))

    def test_gate_and_child_environment_precede_launch(self):
        before, after = SOURCE.split('[Diagnostics.Process]::Start($start)')
        gate = before.split('Add-Type')[0]
        self.assertIn('!$ConfirmDisposable', gate)
        for name, value in {
            'GITHUB_ACTIONS': 'true', 'RUNNER_ENVIRONMENT': 'github-hosted',
            'RUNNER_OS': 'Windows', 'RUNNER_ARCH': 'X64', 'GITHUB_WORKFLOW': 'Build',
            'GITHUB_JOB': 'desktop', 'GITHUB_EVENT_NAME': 'push', 'GITHUB_REF': 'refs/heads/main',
        }.items():
            self.assertIn(f"$env:{name} -cne '{value}'", gate)
        self.assertIn("'VELUM_CONFIG_DIR'", before)
        self.assertIn('$start.EnvironmentVariables[$key] = $dir', before)
        self.assertIn("$start.EnvironmentVariables['VELUM_TOKEN_FILE'] = $token", before)
        self.assertNotIn('WriteAllText($token', SOURCE)
        self.assertIn('Assert-VelumSelection 0', before)
        self.assertLess(after.index('$app.WaitForExit(15000)'), after.index('Assert-VelumSelection 50'))
        self.assertIn('Remove-Item -LiteralPath $dir', after)

    def test_only_process_scoped_navigation_and_selection_are_invoked(self):
        view = VIEW.read_text(encoding='utf-8')
        self.assertNotRegex(SOURCE + view, r'(?i)RootElement|SendKeys|SendInput|keybd_event|mouse_event|Clipboard|SetFocus|PostMessage|SendMessage')
        self.assertIn('[WindowsFlutterView]::new($hwnd, $app.Id)', SOURCE)
        self.assertIn('owner != process', view)
        self.assertIn('VerifyOwner(parent);', view)
        self.assertIn('FindWindowEx(parent, IntPtr.Zero, "FLUTTERVIEW", null)', view)
        self.assertLess(view.index('VerifyOwner(view);'), view.index('AccessibleObjectFromWindow(view,'))
        self.assertIn('match != null) throw', view)
        self.assertEqual(view.count('.accDoDefaultAction('), 1)
        self.assertLess(view.rindex('VerifyOwner(view);'), view.index('.accDoDefaultAction('))
        actions = ['Серверы', 'VelumFixtureB', 'Избранное', REVEAL, 'Избранное', 'VelumFixtureC',
                   'Сбросить фильтры', 'VelumProvider1', 'Подключение']
        allowlist = SOURCE.split('$Label -cnotin @(')[1].split('))) {')[0]
        self.assertEqual(re.findall(r"'([^']+)'", allowlist), list(dict.fromkeys(actions)))
        self.assertEqual(re.findall(r"Wait-VelumButton '([^']+)' -Activate", SOURCE), actions)
        self.assertEqual(re.findall(r"Wait-VelumButton '([^']+)' -Selected", SOURCE),
                         ['VelumFixtureA', 'VelumFixtureB', 'Избранное', 'Все', 'VelumFixtureB',
                          'Избранное', 'VelumFixtureC', 'VelumFixtureC'])
        self.assertEqual(SOURCE.count("Wait-VelumButton 'Подключить'"), 2)
        self.assertTrue(SCRIPT.read_bytes().startswith(b'\xef\xbb\xbf'))  # Windows PowerShell 5.1

    def test_reveal_resets_favorites_without_replacing_the_selection(self):
        steps = [line.strip() for line in SOURCE.splitlines() if line.strip().startswith('Wait-VelumButton ')]
        start = steps.index("Wait-VelumButton 'VelumFixtureB' -Selected")
        end = steps.index("Wait-VelumButton 'VelumFixtureC' -Activate")
        self.assertEqual(steps[start:end], [
            "Wait-VelumButton 'VelumFixtureB' -Selected",
            "Wait-VelumButton 'VelumFixtureA'",
            "Wait-VelumButton 'Избранное' -Activate",
            "Wait-VelumButton 'Избранное' -Selected",
            "Wait-VelumButton 'VelumFixtureC'",
            f"Wait-VelumButton '{REVEAL}' -Activate",
            "Wait-VelumButton 'Все' -Selected",
            "Wait-VelumButton 'VelumFixtureB' -Selected",
            "Wait-VelumButton 'VelumFixtureA'",
            "Wait-VelumButton 'Избранное' -Activate",
            "Wait-VelumButton 'Избранное' -Selected",
        ])
        # The packaged probe invokes the button, not the physical shortcut.
        servers = (ROOT / 'app/lib/arena_servers.dart').read_text(encoding='utf-8')
        self.assertRegex(servers, r'LogicalKeyboardKey\.keyJ, control: true\):\s*VoidCallbackIntent\(_showSelected\)')
        self.assertIn(f"'{REVEAL}'", servers)
        self.assertRegex(servers, r"'К выбранному серверу \(Ctrl\+J\)',\s*onPressed: _showSelected,")

    def test_invalidated_tree_requires_fresh_probe_before_dispatch(self):
        view = VIEW.read_text(encoding='utf-8')
        traversal, handler = view.split('catch (ArgumentException ex)')
        self.assertNotIn('when (', handler)
        self.assertIn('if (ex.HResult != unchecked((int)0x80070057)) throw;', handler)
        self.assertIn('node.get_accChild(i)', traversal)
        self.assertIn('node.get_accState(Self)', traversal)
        self.assertIn('return false;', handler.split('catch (COMException')[0])
        dispatch = handler.split('if (match == null || !ExpectedState(state, selected)) return false;')[1]
        self.assertIn('match.accDoDefaultAction(Self);', dispatch)
        self.assertNotRegex(dispatch, r'\b(?:try|catch)\b')
        wait = SOURCE.split('function Wait-VelumButton')[1].split('$fixture =')[0]
        self.assertLess(wait.index('do {'), wait.index('[WindowsFlutterView]::new'))
        self.assertIn('} while ($timer.Elapsed.TotalSeconds -lt 20)\n    throw', wait)

    def test_client_still_guards_http_and_offline_selection(self):
        client = (ROOT / 'app/lib/client.dart').read_text(encoding='utf-8')
        for key in ['VELUM_TOKEN_FILE', 'VELUM_CONFIG_DIR']:
            self.assertIn(f"Platform.environment['{key}']", client)
        request = client.split('Future<Map<String, dynamic>> _request(')[1]
        self.assertLess(request.index('await _tokenFile.readAsString()'),
                        request.index('HttpClient()'))
        self.assertRegex(client, r'if \(!running\) return (?:androidVpn \? _selectWhileIdle\(index\) : )?select\(index\);')

    @unittest.skipUnless(POWERSHELL and os.name == 'nt', 'Windows PowerShell unavailable')
    def test_native_selection_and_visibility_filters(self):
        # Compile and exercise the real matcher without opening a window or invoking COM.
        with tempfile.TemporaryDirectory() as temp:
            path = Path(temp) / 'matcher.ps1'
            path.write_text(r"""
$ErrorActionPreference = 'Stop'
Add-Type -Path $args[0] -ReferencedAssemblies 'System.dll','Accessibility.dll'
if (![WindowsFlutterView]::Matches('VelumFixtureA', "VelumFixtureA`nSOCKS5")) { throw 'Merged row' }
if (![WindowsFlutterView]::Matches('VelumProvider1', "VelumProvider1`n50")) { throw 'Provider' }
if ([WindowsFlutterView]::Matches('VelumProvider1', 'VelumProvider10')) { throw 'Provider prefix' }
if ([WindowsFlutterView]::Matches('VelumFixtureA', 'VelumFixtureAB')) { throw 'Prefix' }
if ([WindowsFlutterView]::Matches('Серверы', 'Мои Серверы')) { throw 'Partial button' }
$reveal = 'К выбранному серверу (Ctrl+J) — сбросить фильтры'
if (![WindowsFlutterView]::Matches($reveal, $reveal)) { throw 'Exact reveal action' }
if ([WindowsFlutterView]::Matches($reveal, 'К выбранному серверу (Ctrl+J)')) { throw 'Wrong reveal state' }
if ([WindowsFlutterView]::Matches($reveal, "$reveal extra")) { throw 'Partial reveal action' }
if (![WindowsFlutterView]::ExpectedState(2, $true)) { throw 'Selected' }
if (![WindowsFlutterView]::ExpectedState(0, $false)) { throw 'Available' }
if ([WindowsFlutterView]::ExpectedState(0, $true)) { throw 'Missing selection' }
foreach ($state in 1,2,0x8000,0x10000) {
    if ([WindowsFlutterView]::ExpectedState($state, $false)) { throw 'Unavailable or selected' }
}
""", encoding='utf-8-sig')
            subprocess.run([POWERSHELL, '-NoProfile', '-NonInteractive', '-File', str(path),
                            str(VIEW)], check=True, timeout=30)

    @unittest.skipUnless(POWERSHELL, 'PowerShell unavailable')
    def test_powershell_parser_and_persistence_refusals(self):
        # Parse the whole probe, execute only its fixture and persistence check.
        check = SOURCE[SOURCE.index('function Assert-VelumSelection'):SOURCE.index('$app = $null')]
        self.assertNotIn('::Start(', check)
        with tempfile.TemporaryDirectory() as temp:
            path = Path(temp) / 'offline.ps1'
            fixture = Path(temp) / 'fixture.json'
            fixture.write_bytes(subprocess.check_output(
                [sys.executable, '-IB', str(ROOT / 'scripts/testdata/windows_ui_fixture.py')], timeout=10))
            path.write_text(r"""
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
$null = [scriptblock]::Create([IO.File]::ReadAllText($args[0]))
$fixture = [IO.File]::ReadAllText($args[1])
$profiles = Join-Path $PSScriptRoot 'profiles.json'
$token = Join-Path $PSScriptRoot 'token'
""" + check + r"""
[IO.File]::WriteAllText($profiles, $fixture)
Assert-VelumSelection 0
$saved = $fixture | ConvertFrom-Json
$saved.selected = 50
[IO.File]::WriteAllText($profiles, ($saved | ConvertTo-Json -Depth 5))
Assert-VelumSelection 50
foreach ($case in 'unchanged','renamed','owner','favorite','provider','proxy','token') {
    $doc = $fixture | ConvertFrom-Json
    if ($case -ne 'unchanged') { $doc.selected = 50 }
    if ($case -eq 'renamed') { $doc.profiles[193].name = 'unexpected' }
    if ($case -eq 'owner') { $doc.profiles[50].subscriptionId = 'provider-1' }
    if ($case -eq 'favorite') { $doc.profiles[50].favorite = $false }
    if ($case -eq 'provider') { $doc.subscriptions[2].autoUpdate = $true }
    if ($case -eq 'proxy') { $doc.settings.systemProxy = $true }
    if ($case -eq 'token') { [IO.File]::WriteAllText($token, '') }
    [IO.File]::WriteAllText($profiles, ($doc | ConvertTo-Json -Depth 5))
    try { Assert-VelumSelection 50 } catch { continue }
    throw "Accepted $case"
}
""", encoding='utf-8-sig')
            subprocess.run([POWERSHELL, '-NoProfile', '-NonInteractive', '-File', str(path),
                            str(SCRIPT), str(fixture)], check=True, timeout=30)


if __name__ == '__main__':
    unittest.main()
