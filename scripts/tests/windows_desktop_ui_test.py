"""Offline Windows GUI probe contracts. Never launch Velum or load UI Automation."""
import json
from pathlib import Path
import re
import shutil
import subprocess
import tempfile
import unittest
from urllib.parse import urlsplit


ROOT = Path(__file__).resolve().parents[2]
SCRIPT = ROOT / 'scripts/test-windows-desktop-ui.ps1'
SOURCE = SCRIPT.read_text(encoding='utf-8-sig')
POWERSHELL = shutil.which('powershell') or shutil.which('pwsh')


class DesktopUiTest(unittest.TestCase):
    def test_isolated_local_profiles(self):
        fixture = json.loads(SOURCE.split("$fixture = @'\n")[1].split("\n'@")[0])
        self.assertEqual(fixture['version'], 2)
        self.assertEqual(fixture['selected'], 0)
        self.assertEqual(fixture['subscriptions'], [])
        self.assertEqual(fixture['settings'], dict.fromkeys(
            ['autoConnect', 'reconnect', 'systemProxy', 'autostart',
             'geoAutoUpdate', 'minimizeToTray'], False))
        self.assertEqual([row['name'] for row in fixture['profiles']],
                         ['VelumFixtureA', 'VelumFixtureB'])
        endpoints = [urlsplit(row['uri']) for row in fixture['profiles']]
        self.assertEqual(len(set(endpoints)), 2)
        for endpoint in endpoints:
            self.assertEqual(endpoint.netloc, f'127.0.0.1:{endpoint.port}')
            self.assertEqual(endpoint.scheme, 'socks5')
            self.assertFalse(endpoint.path or endpoint.query or endpoint.fragment)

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
        self.assertLess(after.index('$app.WaitForExit(15000)'), after.index('Assert-VelumSelection 1'))
        self.assertIn('Remove-Item -LiteralPath $dir', after)

    def test_only_process_scoped_navigation_and_selection_are_invoked(self):
        self.assertNotRegex(SOURCE, r'(?i)RootElement|SendKeys|SendInput|mouse_event|Clipboard|SetFocus')
        self.assertIn('$window.Current.ProcessId -ne $app.Id', SOURCE)
        self.assertIn('$info.ProcessId -ne $app.Id', SOURCE)
        self.assertIn('$found.Count -gt 1', SOURCE)
        self.assertEqual(SOURCE.count('.Invoke()'), 3)
        self.assertEqual(re.findall(r"\(Wait-VelumButton '([^']+)'\)\.Invoke\(\)", SOURCE),
                         ['Серверы', 'VelumFixtureB', 'Подключение'])
        self.assertEqual(re.findall(r"Wait-VelumButton '([^']+)' -Disabled", SOURCE),
                         ['VelumFixtureA', 'VelumFixtureB'])
        self.assertTrue(SCRIPT.read_bytes().startswith(b'\xef\xbb\xbf'))  # Windows PowerShell 5.1

    def test_client_still_guards_http_and_offline_selection(self):
        client = (ROOT / 'app/lib/client.dart').read_text(encoding='utf-8')
        for key in ['VELUM_TOKEN_FILE', 'VELUM_CONFIG_DIR']:
            self.assertIn(f"Platform.environment['{key}']", client)
        request = client.split('Future<Map<String, dynamic>> _request(')[1]
        self.assertLess(request.index('await _tokenFile.readAsString()'),
                        request.index('HttpClient()'))
        self.assertIn('if (!running) return select(index);', client)

    @unittest.skipUnless(POWERSHELL, 'PowerShell unavailable')
    def test_powershell_parser_and_persistence_refusals(self):
        # Parse the whole probe, execute only its fixture and persistence check.
        check = SOURCE[SOURCE.index('$fixture ='):SOURCE.index('$app = $null')]
        self.assertNotIn('::Start(', check)
        with tempfile.TemporaryDirectory() as temp:
            path = Path(temp) / 'offline.ps1'
            path.write_text(r"""
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
$null = [scriptblock]::Create([IO.File]::ReadAllText($args[0]))
$profiles = Join-Path $PSScriptRoot 'profiles.json'
$token = Join-Path $PSScriptRoot 'token'
""" + check + r"""
[IO.File]::WriteAllText($profiles, $fixture)
Assert-VelumSelection 0
foreach ($case in 'unchanged','renamed','proxy','token') {
    $doc = $fixture | ConvertFrom-Json
    if ($case -ne 'unchanged') { $doc.selected = 1 }
    if ($case -eq 'renamed') { $doc.profiles[1].name = 'unexpected' }
    if ($case -eq 'proxy') { $doc.settings.systemProxy = $true }
    if ($case -eq 'token') { [IO.File]::WriteAllText($token, '') }
    [IO.File]::WriteAllText($profiles, ($doc | ConvertTo-Json -Depth 5))
    try { Assert-VelumSelection 1 } catch { continue }
    throw "Accepted $case"
}
""", encoding='utf-8-sig')
            subprocess.run([POWERSHELL, '-NoProfile', '-NonInteractive', '-File', str(path),
                            str(SCRIPT)], check=True, timeout=30)


if __name__ == '__main__':
    unittest.main()
