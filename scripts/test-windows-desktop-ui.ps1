# Windows PowerShell 5.1, immediately after flutter build windows --release.
# Run only in the Build desktop job on a disposable interactive hosted runner.
param([switch]$ConfirmDisposable)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

if (!$ConfirmDisposable -or [Environment]::OSVersion.Platform -ne 'Win32NT' -or
    $env:GITHUB_ACTIONS -cne 'true' -or $env:RUNNER_ENVIRONMENT -cne 'github-hosted' -or
    $env:RUNNER_OS -cne 'Windows' -or $env:RUNNER_ARCH -cne 'X64' -or
    $env:GITHUB_WORKFLOW -cne 'Build' -or $env:GITHUB_JOB -cne 'desktop' -or
    $env:GITHUB_EVENT_NAME -cne 'push' -or $env:GITHUB_REF -cne 'refs/heads/main' -or
    !$env:RUNNER_TEMP -or ![Environment]::UserInteractive -or
    [Diagnostics.Process]::GetCurrentProcess().SessionId -eq 0) {
    throw 'Refusing GUI probe outside an interactive disposable Windows Build job with -ConfirmDisposable.'
}

Add-Type -AssemblyName UIAutomationClient, UIAutomationTypes
$release = (Resolve-Path -LiteralPath "$PSScriptRoot\..\app\build\windows\x64\runner\Release").Path
$exe = Join-Path $release 'velum.exe'
if (!(Test-Path -LiteralPath $exe -PathType Leaf) -or
    (Get-Process -Name velum,velumd -ErrorAction SilentlyContinue) -or
    (Get-Service -Name Velum -ErrorAction SilentlyContinue)) {
    throw 'Expected a fresh Windows GUI build without an existing Velum instance or service.'
}

# Match complete labels. A server row may merge its name, transport and address
# into one accessible name. Never use coordinates, focus, or global input.
function Wait-VelumButton([string]$Label, [switch]$Disabled) {
    $timer = [Diagnostics.Stopwatch]::StartNew()
    $condition = [Windows.Automation.PropertyCondition]::new(
        [Windows.Automation.AutomationElement]::ControlTypeProperty,
        [Windows.Automation.ControlType]::Button)
    do {
        $app.Refresh()
        if ($app.HasExited) { throw "Velum exited before finding $Label" }
        $hwnd = $app.MainWindowHandle
        if ($hwnd -ne [IntPtr]::Zero) {
            try {
                $window = [Windows.Automation.AutomationElement]::FromHandle($hwnd)
                if ($window.Current.ProcessId -ne $app.Id) { throw 'Unexpected window owner' }
                $buttons = $window.FindAll([Windows.Automation.TreeScope]::Descendants, $condition)
                $found = @(
                    foreach ($button in $buttons) {
                        $info = $button.Current
                        if ($info.ProcessId -ne $app.Id -or $info.IsOffscreen) { continue }
                        if ($info.Name -ceq $Label -or
                            ($Label -in @('VelumFixtureA', 'VelumFixtureB') -and
                             ($info.Name -split '\s+') -ccontains $Label)) {
                            $button
                        }
                    }
                )
                if ($found.Count -gt 1) { throw "Ambiguous button: $Label" }
                if ($found.Count -eq 1 -and $found[0].Current.IsEnabled -eq (!$Disabled)) {
                    if ($Disabled) { return }
                    $pattern = $null
                    if ($found[0].TryGetCurrentPattern(
                        [Windows.Automation.InvokePattern]::Pattern, [ref]$pattern)) {
                        return $pattern
                    }
                }
            } catch [Windows.Automation.ElementNotAvailableException] {
                # Flutter may replace the semantics tree while navigating.
            }
        }
        Start-Sleep -Milliseconds 200
    } while ($timer.Elapsed.TotalSeconds -lt 20)
    throw "UI Automation did not expose a unique visible button in the expected state: $Label (disabled=$Disabled)"
}

$fixture = @'
{
  "version": 2, "selected": 0, "subscriptions": [],
  "profiles": [
    {"name": "VelumFixtureA", "uri": "socks5://127.0.0.1:41001"},
    {"name": "VelumFixtureB", "uri": "socks5://127.0.0.1:41002"}
  ],
  "settings": {
    "autoConnect": false, "reconnect": false, "systemProxy": false,
    "autostart": false, "geoAutoUpdate": false, "minimizeToTray": false
  }
}
'@

function Assert-VelumSelection([int]$Expected) {
    $doc = [IO.File]::ReadAllText($profiles) | ConvertFrom-Json
    $original = $fixture | ConvertFrom-Json
    if ($doc.version -ne 2 -or ($doc.selected -isnot [int] -and $doc.selected -isnot [long]) -or
        $doc.selected -ne $Expected -or
        $doc.profiles.Count -ne 2 -or $doc.subscriptions.Count -ne 0 -or
        (Test-Path -LiteralPath $token)) {
        throw 'Unexpected persisted selection, profile count, subscriptions or token'
    }
    foreach ($index in 0,1) {
        if ($doc.profiles[$index].name -cne $original.profiles[$index].name -or
            $doc.profiles[$index].uri -cne $original.profiles[$index].uri) {
            throw 'Unexpected change to synthetic profiles'
        }
    }
    foreach ($key in $original.settings.PSObject.Properties.Name) {
        if ($doc.settings.$key -isnot [bool] -or $doc.settings.$key) {
            throw "Unexpected setting: $key"
        }
    }
}

$app = $null
$dir = Join-Path $env:RUNNER_TEMP ("velum-ui-" + [Guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $dir | Out-Null
try {
    $profiles = Join-Path $dir 'profiles.json'
    $token = Join-Path $dir 'missing-token'
    [IO.File]::WriteAllText($profiles, $fixture, [Text.UTF8Encoding]::new($false))
    Assert-VelumSelection 0

    $start = [Diagnostics.ProcessStartInfo]::new($exe)
    $start.UseShellExecute = $false
    $start.WorkingDirectory = $release
    foreach ($key in 'HOME','USERPROFILE','APPDATA','LOCALAPPDATA','VELUM_CONFIG_DIR') {
        $start.EnvironmentVariables[$key] = $dir
    }
    # Missing file is intentional. The client must fail before creating an
    # HTTP client, including on periodic status refreshes.
    $start.EnvironmentVariables['VELUM_TOKEN_FILE'] = $token
    $app = [Diagnostics.Process]::Start($start)

    $null = Wait-VelumButton 'Подключить'
    $null = Wait-VelumButton 'Настройки'
    (Wait-VelumButton 'Серверы').Invoke()
    Wait-VelumButton 'VelumFixtureA' -Disabled
    (Wait-VelumButton 'VelumFixtureB').Invoke()
    Wait-VelumButton 'VelumFixtureB' -Disabled
    $null = Wait-VelumButton 'VelumFixtureA'
    (Wait-VelumButton 'Подключение').Invoke()
    $null = Wait-VelumButton 'Подключить'

    # WM_CLOSE exercises the runner's closeRequested -> closeConfirmed path.
    if (!$app.CloseMainWindow() -or !$app.WaitForExit(15000) -or $app.ExitCode -ne 0) {
        throw 'Velum did not exit cleanly'
    }
    Assert-VelumSelection 1
} finally {
    if ($null -ne $app) {
        if (!$app.HasExited) {
            $app.Kill()
            if (!$app.WaitForExit(5000)) { throw 'Velum cleanup timed out' }
        }
        $app.Dispose()
    }
    Remove-Item -LiteralPath $dir -Recurse -Force
}
Write-Output 'VELUM_WINDOWS_UI_SELECTION_AND_EXIT_OK'
