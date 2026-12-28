# Windows PowerShell 5.1, after packaging and checking the release ZIP.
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

Add-Type -Path (Join-Path $PSScriptRoot 'testdata\WindowsFlutterView.cs') `
    -ReferencedAssemblies 'System.dll','Accessibility.dll'
$archive = (Resolve-Path -LiteralPath "$PSScriptRoot\..\dist\velum-windows-x64.zip").Path
$digest = (Get-FileHash -LiteralPath $archive -Algorithm SHA256).Hash.ToLowerInvariant()
if ([IO.File]::ReadAllText("$archive.sha256").Trim() -cne "$digest  velum-windows-x64.zip" -or
    (Get-Process -Name velum,velumd -ErrorAction SilentlyContinue) -or
    (Get-Service -Name Velum -ErrorAction SilentlyContinue)) {
    throw 'Expected a verified Windows ZIP without an existing Velum instance or service.'
}

# A selected row is checked via its native selected state. Never click the
# connection button or retry an action after dispatch, even on a COM error.
function Wait-VelumButton([string]$Label, [switch]$Selected, [switch]$Activate) {
    if ($Activate -and ($Selected -or $Label -cnotin @('Серверы','VelumFixtureB','Избранное',
            'VelumFixtureC','Сбросить фильтры','VelumProvider1','Подключение'))) {
        throw 'Unexpected desktop action'
    }
    $timer = [Diagnostics.Stopwatch]::StartNew()
    $status = 'waiting for main window'
    do {
        $app.Refresh()
        if ($app.HasExited) { throw "Velum exited before finding $Label" }
        $hwnd = $app.MainWindowHandle
        if ($hwnd -ne [IntPtr]::Zero) {
            $view = [WindowsFlutterView]::new($hwnd, $app.Id)
            if ($view.Probe($Label, $Selected.IsPresent, $Activate.IsPresent)) {
                Write-Host "Verified $Label ($($view.Status))"
                return
            }
            $status = $view.Status
        }
        Start-Sleep -Milliseconds 200
    } while ($timer.Elapsed.TotalSeconds -lt 20)
    throw "MSAA did not expose a unique visible button $Label (selected=$Selected, $status)"
}

$fixture = python -IB "$PSScriptRoot\testdata\windows_ui_fixture.py"
if ($LASTEXITCODE -ne 0) { throw 'Failed to generate offline profiles' }

function Assert-VelumSelection([int]$Expected) {
    $doc = [IO.File]::ReadAllText($profiles) | ConvertFrom-Json
    $original = $fixture | ConvertFrom-Json
    if ($doc.version -ne 2 -or ($doc.selected -isnot [int] -and $doc.selected -isnot [long]) -or
        $doc.selected -ne $Expected -or
        $doc.profiles.Count -ne 194 -or $doc.subscriptions.Count -ne 4 -or
        (Test-Path -LiteralPath $token)) {
        throw 'Unexpected persisted selection, profile count, subscriptions or token'
    }
    # Velum adds default fields on save. Every original field, type and
    # position must survive, including favorite flags and provider ownership.
    foreach ($collection in 'profiles','subscriptions') {
        for ($i = 0; $i -lt $doc.$collection.Count; $i++) {
            $row = $doc.$collection[$i]
            foreach ($field in $original.$collection[$i].PSObject.Properties) {
                $key = $field.Name
                if (!$field.Value.Equals($row.$key)) {
                    throw "Unexpected change to $collection at index $i ($key)"
                }
            }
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
    # Only the verified ZIP produced in this job. Keep the executable
    # directory separate from the child's disposable configuration.
    $release = Join-Path $dir 'package'
    python -IB -m zipfile -e $archive $release
    if ($LASTEXITCODE -ne 0) { throw 'Could not extract the Windows ZIP' }
    $exe = Join-Path $release 'velum.exe'
    if (!(Test-Path -LiteralPath $exe -PathType Leaf)) { throw 'Missing packaged GUI' }
    Write-Host "Testing velum-windows-x64.zip SHA256 $digest"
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

    Wait-VelumButton 'Подключить'
    Wait-VelumButton 'Настройки'
    Wait-VelumButton 'Серверы' -Activate
    Wait-VelumButton 'VelumFixtureA' -Selected
    Wait-VelumButton 'VelumFixtureB' -Activate
    Wait-VelumButton 'VelumFixtureB' -Selected
    Wait-VelumButton 'VelumFixtureA'
    # C is the only favorite, initially outside the lazy viewport. Select
    # it in the filtered list, then find it again in the full second group.
    Wait-VelumButton 'Избранное' -Activate
    Wait-VelumButton 'Избранное' -Selected
    Wait-VelumButton 'VelumFixtureC' -Activate
    Wait-VelumButton 'VelumFixtureC' -Selected
    Wait-VelumButton 'Сбросить фильтры' -Activate
    Wait-VelumButton 'VelumFixtureB'
    Wait-VelumButton 'VelumProvider1' -Activate
    Wait-VelumButton 'VelumFixtureC' -Selected
    Wait-VelumButton 'Подключение' -Activate
    Wait-VelumButton 'Подключить'

    # WM_CLOSE exercises the runner's closeRequested -> closeConfirmed path.
    if (!$app.CloseMainWindow() -or !$app.WaitForExit(15000) -or $app.ExitCode -ne 0) {
        throw 'Velum did not exit cleanly'
    }
    Assert-VelumSelection 50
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
