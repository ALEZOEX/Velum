param(
  [Parameter(Mandatory = $true)][string]$DaemonBinary,
  [Parameter(Mandatory = $true)][string]$CoreFixture,
  [switch]$DisposableVM
)

$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $false
if (-not $DisposableVM) { throw 'Explicit -DisposableVM authorization required; never run on a physical host.' }
if ($env:GITHUB_ACTIONS -eq 'true' -and ($env:RUNNER_ENVIRONMENT -cne 'github-hosted' -or
    $env:RUNNER_OS -cne 'Windows' -or $env:RUNNER_ARCH -cne 'X64' -or $env:GITHUB_JOB -cne 'daemon-windows-unit')) {
  throw 'SCM tests in Actions require the disposable hosted Windows security job.'
}
$model = (Get-CimInstance Win32_ComputerSystem).Model
if ($model -notmatch 'Virtual Machine|VMware|VirtualBox|KVM|QEMU|Virtual Platform|HVM domU') {
  throw "Refusing SCM/ACL experiments on an unrecognized VM model: $model"
}
$identity = [Security.Principal.WindowsIdentity]::GetCurrent()
$principal = [Security.Principal.WindowsPrincipal]::new($identity)
if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) { throw 'An elevated disposable VM is required.' }
$root = Join-Path ([Environment]::GetFolderPath('CommonApplicationData')) 'Velum'
$serviceKey = 'HKLM:\SYSTEM\CurrentControlSet\Services\Velum'
$eventSource = 'HKLM:\SYSTEM\CurrentControlSet\Services\EventLog\Application\Velum'
if ((Get-Service Velum -ErrorAction SilentlyContinue) -or (Test-Path -LiteralPath $root) -or
    (Test-Path -LiteralPath $serviceKey) -or (Test-Path -LiteralPath $eventSource)) {
  throw 'Use a clean disposable VM: existing Velum service, event source or tree must not be touched.'
}
$daemon = (Resolve-Path -LiteralPath $DaemonBinary).Path
$core = (Resolve-Path -LiteralPath $CoreFixture).Path
# Both commands are local, version-only; the fixture refuses run/check/connect.
if ((& $core version) -ne 'sing-box version 1.12.12' -or $LASTEXITCODE -ne 0) { throw 'Unexpected inert fixture.' }
$port = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, 27841)
$port.Start()
$port.Stop()

# All impersonated code runs in C#, not PowerShell scriptblocks on an arbitrary
# runspace thread. Failed logon/impersonation cannot silently probe as admin.
Add-Type -TypeDefinition @'
using System;
using System.ComponentModel;
using System.Runtime.InteropServices;
using System.Security.Principal;
using Microsoft.Win32.SafeHandles;
public static class VelumF1Access {
    [DllImport("advapi32.dll", CharSet=CharSet.Unicode, SetLastError=true)]
    static extern bool LogonUser(string user, string domain, string password, int type, int provider, out SafeAccessTokenHandle token);
    [DllImport("kernel32.dll", CharSet=CharSet.Unicode, SetLastError=true)]
    static extern SafeFileHandle CreateFile(string name, uint access, uint share, IntPtr attrs, uint disposition, uint flags, IntPtr template);
    [DllImport("kernel32.dll", SetLastError=true)]
    static extern SafeWaitHandle OpenProcess(uint access, bool inherit, uint pid);
    [DllImport("kernel32.dll", SetLastError=true)]
    static extern uint WaitForSingleObject(SafeWaitHandle process, uint milliseconds);
    public static SafeWaitHandle Observe(uint pid) {
        var handle = OpenProcess(0x00100000, false, pid); // SYNCHRONIZE only
        if (handle.IsInvalid) throw new Win32Exception(Marshal.GetLastWin32Error());
        return handle;
    }
    public static bool Exited(SafeWaitHandle process, uint milliseconds) {
        switch (WaitForSingleObject(process, milliseconds)) {
            case 0: return true;
            case 258: return false; // WAIT_TIMEOUT
            default: throw new Win32Exception(Marshal.GetLastWin32Error());
        }
    }
    [StructLayout(LayoutKind.Sequential)]
    public struct FileInfo {
        public uint Attributes;
        public System.Runtime.InteropServices.ComTypes.FILETIME Created, Accessed, Modified;
        public uint Volume, SizeHigh, SizeLow, Links, IndexHigh, IndexLow;
    }
    [DllImport("kernel32.dll", SetLastError=true)]
    static extern bool GetFileInformationByHandle(SafeFileHandle file, out FileInfo info);
    public static string FileId(string path) {
        // Read attributes only, share read/write/delete. Release the handle
        // before invoking the installer so a sharing violation cannot help it.
        using (var file = CreateFile(path, 0x80, 7, IntPtr.Zero, 3, 0x02200000, IntPtr.Zero)) {
            FileInfo info;
            if (file.IsInvalid || !GetFileInformationByHandle(file, out info))
                throw new Win32Exception(Marshal.GetLastWin32Error());
            return info.Volume.ToString("X8") + info.IndexHigh.ToString("X8") + info.IndexLow.ToString("X8");
        }
    }
    public static int Probe(string user, string password, string sid, string path, uint access) {
        SafeAccessTokenHandle token;
        if (!LogonUser(user, ".", password, 2, 0, out token)) throw new Win32Exception(Marshal.GetLastWin32Error());
        using (token) {
            return WindowsIdentity.RunImpersonated(token, () => {
                using (var actual = WindowsIdentity.GetCurrent()) {
                    if (actual.User.Value != sid) throw new Exception("Wrong probe identity");
                    var admin = new WindowsPrincipal(actual);
                    if (admin.IsInRole(WindowsBuiltInRole.Administrator)) throw new Exception("Probe account is an administrator");
                }
                using (var file = CreateFile(path, access, 7, IntPtr.Zero, 3, 0x02200000, IntPtr.Zero)) {
                    return file.IsInvalid ? Marshal.GetLastWin32Error() : 0;
                }
            });
        }
    }
}
'@

$checks = [Collections.Generic.List[string]]::new()
function Pass([string]$name) { $checks.Add($name); Write-Host "PASS: $name" }
function Assert-ServiceAbsent {
  if (Get-Service Velum -ErrorAction SilentlyContinue) { throw 'Unexpected SCM registration after refused installation.' }
}
function Invoke-Installer([string]$action, [bool]$success, [string]$binary = $daemon, [string]$failurePattern = '',
                          [string]$corePath = $core, [string]$xrayPath = $xray, [string]$interfaceName = '',
                          [string[]]$guiRefusalArgs = @()) {
  $arguments = @('--service', $action)
  $gui = $action.StartsWith('gui-install:')
  if ($action -eq 'install' -or $gui) {
    if ($corePath) { $arguments += @('--core', $corePath) }
    if ($xrayPath) { $arguments += @('--xray', $xrayPath) }
    if ($interfaceName) { $arguments += @('--interface', $interfaceName) }
  }
  if ($guiRefusalArgs.Count) {
    if (!$gui -or $success) { throw 'Extra GUI arguments are for negative tests only.' }
    $arguments += $guiRefusalArgs
  }
  $output = & $binary @arguments 2>&1
  $code = $LASTEXITCODE
  Assert-DesktopData
  if ($gui -and !$success -and ($code -ne 1 -or ($output -join ' ') -match 'S-1-[0-9]+-')) {
    throw 'Unexpected GUI refusal exit code or disclosure of a SID.'
  }
  $label = if ($gui) { 'gui-install' } else { $action }
  if (($code -eq 0) -ne $success) { throw "Installer $label exit=$code : $output" }
  if ($failurePattern -and (($output -join ' ') -notmatch $failurePattern)) {
    throw "Wrong refusal during $label : $output"
  }
  if (-not $success) { Write-Host "Expected refusal: $output" }
}
function Assert-ACL([string]$path, [bool]$directory, [bool]$token) {
  $acl = Get-Acl -LiteralPath $path
  $owner = $acl.GetOwner([Security.Principal.SecurityIdentifier]).Value
  if ($owner -notin @('S-1-5-18', 'S-1-5-32-544') -or -not $acl.AreAccessRulesProtected) { throw "Unsafe owner/inheritance: $path" }
  $rules = @($acl.GetAccessRules($true, $true, [Security.Principal.SecurityIdentifier]))
  $want = @{ 'S-1-5-18' = 0x1f01ff; 'S-1-5-32-544' = 0x1f01ff }
  $want[$identity.User.Value] = $(if ($token) { 0x120089 } else { 0x1200a9 })
  if ($rules.Count -ne $want.Count) { throw "Unexpected ACE count: $path" }
  foreach ($rule in $rules) {
    $sid = $rule.IdentityReference.Value
    $flags = $(if ($directory) { 3 } else { 0 })
    if (-not $want.ContainsKey($sid) -or [uint32]$rule.FileSystemRights -ne $want[$sid] -or
        $rule.AccessControlType -ne 'Allow' -or $rule.IsInherited -or
        [int]$rule.InheritanceFlags -ne $flags -or [int]$rule.PropagationFlags -ne 0) { throw "Unexpected ACE: $path : $rule" }
    $want.Remove($sid)
  }
  if ($want.Count -ne 0) { throw "Missing ACE: $path" }
  Write-Host "Verified descriptor: $path $($acl.Sddl)"
}
function Set-Sddl([string]$path, [string]$sddl) {
  $acl = Get-Acl -LiteralPath $path
  $acl.SetSecurityDescriptorSddlForm($sddl)
  Set-Acl -LiteralPath $path -AclObject $acl
}
function Assert-OutsideUnchanged {
  if ((Get-FileHash -LiteralPath $outside).Hash -ne $outsideHash -or (Get-Acl -LiteralPath $outside).Sddl -ne $outsideSddl) {
    throw 'Foreign sentinel was modified.'
  }
}
function Get-TreeSnapshot([string[]]$paths = (@($root, (Join-Path $root 'bin')) + $binaries + @($tokenPath))) {
  $objects = @(foreach ($path in $paths) {
    if (!(Test-Path -LiteralPath $path)) { continue }
    $item = Get-Item -LiteralPath $path -Force
    if ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) { throw 'Unexpected reparse point during comparison.' }
    $contents = if ($item.PSIsContainer) {
      Get-ChildItem -LiteralPath $path -Force -Name | Sort-Object
    } else {
      (Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash
    }
    [ordered]@{
      path = $path; id = [VelumF1Access]::FileId($path); modified = $item.LastWriteTimeUtc.Ticks
      acl = (Get-Acl -LiteralPath $path).Sddl; contents = $contents
    }
  })
  # Never print the snapshot. It includes a digest of the API token.
  ConvertTo-Json -InputObject ([ordered]@{ objects = $objects }) -Depth 4 -Compress
}
# Match VelumClient's default path for the installing account. Never create or
# inspect desktop data on a manually supplied VM, or use an environment override.
function New-DesktopFixture {
  $userDir = [Environment]::GetFolderPath('UserProfile')
  $clientHome = if ($null -eq $env:HOME) { $env:USERPROFILE } else { $env:HOME }
  if ((Test-Path Env:VELUM_CONFIG_DIR) -or !$userDir -or $clientHome -ne $userDir) {
    throw 'Expected the default desktop configuration path in the hosted runner profile.'
  }
  $parent = Join-Path $userDir '.config'
  $dir = Join-Path $parent 'velum'
  $createdParent = !(Test-Path -LiteralPath $parent)
  foreach ($path in @($userDir, $parent)) {
    if ($path -eq $parent -and $createdParent) { New-Item -ItemType Directory -Path $parent | Out-Null }
    $item = Get-Item -LiteralPath $path -Force
    if (!$item.PSIsContainer -or ($item.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
      throw 'Refusing redirected desktop fixture path.'
    }
  }
  # No -Force. Existing directories (even empty ones) belong to someone else.
  if (Test-Path -LiteralPath $dir) { throw 'Refusing pre-existing desktop data.' }
  New-Item -ItemType Directory -Path $dir | Out-Null
  $profiles = Join-Path $dir 'profiles.json'
  $backup = Join-Path $dir 'proxy_backup.json'
  $desktop = @{
    version = 2; selected = 0; subscriptions = @(); exclusions = 'example.invalid'
    profiles = @(@{ id = 'fixture'; uri = 'trojan://synthetic@192.0.2.1:443?serverName=edge.invalid#Shared'; favorite = $true })
    settings = @{ theme = 'dark'; proxyPort = 2180; autoConnect = $false }
  }
  $backend = 'Windows WinINet API'
  $journal = @{
    version = 2; backend = $backend; id = [guid]::NewGuid().ToString('N')
    original = @{ desktopEnvironment = $backend; enabled = $false; raw = @{ flags = 1 } }
    applied = @{ desktopEnvironment = $backend; enabled = $true; port = 2180; raw = @{ flags = 3; server = '127.0.0.1:2180' } }
  }
  New-Item -ItemType File -Path $profiles -Value ($desktop | ConvertTo-Json -Depth 6) | Out-Null
  New-Item -ItemType File -Path $backup -Value ($journal | ConvertTo-Json -Depth 6) | Out-Null
  $paths = @($dir, $profiles, $backup)
  return @{
    paths = $paths; ancestors = @($userDir, $parent); snapshot = (Get-TreeSnapshot $paths)
    createdParent = $createdParent; parentId = [VelumF1Access]::FileId($parent)
  }
}
function Assert-DesktopData {
  if (!$desktopFixture) { return }
  foreach ($path in $desktopFixture.ancestors + $desktopFixture.paths) {
    if ((Get-Item -LiteralPath $path -Force).Attributes -band [IO.FileAttributes]::ReparsePoint) {
      throw 'Unexpected desktop fixture redirection.'
    }
  }
  if ([VelumF1Access]::FileId($desktopFixture.ancestors[1]) -cne $desktopFixture.parentId -or
      (Get-TreeSnapshot $desktopFixture.paths) -cne $desktopFixture.snapshot) {
    throw 'Service operation changed the desktop profile store or proxy journal.'
  }
}

function Get-EventSourceSnapshot {
  if (!(Test-Path -LiteralPath $eventSource)) { return 'absent' }
  $key = Get-Item -LiteralPath $eventSource
  try {
    $values = foreach ($name in ($key.GetValueNames() | Sort-Object)) {
      [ordered]@{
        name = $name; kind = $key.GetValueKind($name).ToString()
        data = $key.GetValue($name, $null, [Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames)
      }
    }
    ConvertTo-Json -InputObject ([ordered]@{
      values = @($values); children = @($key.GetSubKeyNames() | Sort-Object)
      acl = (Get-Acl -LiteralPath $eventSource).Sddl
    }) -Depth 5 -Compress
  } finally { $key.Dispose() }
}
function Get-RegistrationSnapshot {
  $registration = @(Get-CimInstance Win32_Service -Filter "Name='Velum'" -ErrorAction Stop |
    Select-Object Name, DisplayName, ProcessId, State, StartName, StartMode, PathName)
  $state = [ordered]@{
    service = $registration
    serviceKey = (Test-Path -LiteralPath $serviceKey)
    eventSource = (Get-EventSourceSnapshot)
  }
  ConvertTo-Json -InputObject $state -Depth 4 -Compress
}
function Assert-InstallRefused([string]$action, [string]$binary, [string]$failurePattern,
                               [string]$corePath = $core, [string]$xrayPath = $xray, [string[]]$guiRefusalArgs = @()) {
  $tree = Get-TreeSnapshot
  $registration = Get-RegistrationSnapshot
  Invoke-Installer $action $false $binary $failurePattern $corePath $xrayPath -guiRefusalArgs $guiRefusalArgs
  if ((Get-TreeSnapshot) -cne $tree) { throw 'Refusal changed the protected service tree.' }
  if ((Get-RegistrationSnapshot) -cne $registration) { throw 'Refusal changed the service or event source.' }
  Assert-OutsideUnchanged
}
function Test-UninstallMismatch([bool]$running) {
  if ($env:GITHUB_ACTIONS -cne 'true') { return }
  $original = Get-CimInstance Win32_Service -Filter "Name='Velum'"
  $before = Get-RegistrationSnapshot
  # Never redirect a running service. Change only its display name to prove
  # refusal before Stop. While stopped, point at the inert, protected fixture.
  if ($running) {
    if ($original.State -ne 'Running') { throw 'Expected a running service.' }
    $field = 'DisplayName'
    $alternate = 'Velum disposable SCM identity check'
  } else {
    if ($original.State -ne 'Stopped') { throw 'Expected a stopped service.' }
    $field = 'PathName'
    $alternate = $original.PathName.Replace($installed, $binaries[1])
  }
  if ($alternate -ceq $original.$field) { throw 'Missing SCM test mutation.' }
  try {
    $change = Invoke-CimMethod -InputObject $original -MethodName Change -Arguments @{ $field = $alternate }
    $changed = Get-CimInstance Win32_Service -Filter "Name='Velum'"
    if ($change.ReturnValue -ne 0 -or $changed.$field -cne $alternate -or
        $changed.State -ne $original.State -or $changed.ProcessId -ne $original.ProcessId) {
      throw "Cannot prepare SCM mismatch for $field."
    }
    Assert-InstallRefused 'uninstall' $daemon 'service registration does not match'
  } finally {
    $current = Get-CimInstance Win32_Service -Filter "Name='Velum'"
    if ($current -and $current.$field -ceq $alternate -and $current.State -eq $original.State) {
      $restore = Invoke-CimMethod -InputObject $current -MethodName Change -Arguments @{ $field = $original.$field }
      if ($restore.ReturnValue -ne 0) { throw "Cannot restore SCM fixture field $field." }
    }
  }
  if ((Get-RegistrationSnapshot) -cne $before) { throw "SCM fixture did not recover after $field mismatch." }
  Pass "uninstall refused mismatched $field with service, PID, files, token and event source preserved"
}
function Expect-Denied([string]$path, [uint32]$access) {
  $code = [VelumF1Access]::Probe($userName, $password, $userSid, $path, $access)
  # ERROR_SHARING_VIOLATION is NOT evidence of ACL protection.
  if ($code -ne 5) { throw "Expected ERROR_ACCESS_DENIED, got $code for $path access=$access" }
}

function Assert-IdleService([bool]$withXray = $true, [switch]$guiTun) {
  $config = Get-CimInstance Win32_Service -Filter "Name='Velum'"
  if (-not $config -or $config.State -ne 'Running' -or $config.StartName -ne 'LocalSystem' -or
      -not $config.PathName.StartsWith($imageArgument + ' ') -or ([bool]($config.PathName -match '(^|\s)--tun(\s|$)') -ne $guiTun.IsPresent)) {
    throw 'Unexpected SCM state, identity, path or TUN flag.'
  }
  # Reuse the initial Bearer header after every upgrade and downgrade.
  $response = Invoke-RestMethod -Uri 'http://127.0.0.1:27841/v1/status' -NoProxy -TimeoutSec 10 -Headers $headers
  if ($response.state -ne 'disconnected' -or $response.engineState -ne 'stopped' -or
      $response.connectionPending -isnot [bool] -or $response.connectionPending -or
      $response.tunAllowed -isnot [bool] -or $response.tunAllowed -ne $guiTun.IsPresent -or
      $response.serviceMode -ne 'windows-service' -or $response.xrayAvailable -isnot [bool] -or
      $response.xrayAvailable -ne $withXray) {
    throw 'Expected an idle service with the requested companion and TUN capability.'
  }
  $denied = Invoke-WebRequest -Uri 'http://127.0.0.1:27841/v1/status' -NoProxy -TimeoutSec 10 -SkipHttpErrorCheck
  if ($denied.StatusCode -ne 401) { throw 'API accepted a missing Bearer token.' }
  $wrong = @{ Authorization = 'Bearer ' + ([Guid]::NewGuid().ToString('N') * 2) }
  $denied = Invoke-WebRequest -Uri 'http://127.0.0.1:27841/v1/status' -NoProxy -TimeoutSec 10 -SkipHttpErrorCheck -Headers $wrong
  if ($denied.StatusCode -ne 401) { throw 'API accepted an unrelated Bearer token.' }
}

function Stop-ObservedService([string]$stage, [switch]$guiTun) {
  $config = Get-CimInstance Win32_Service -Filter "Name='Velum'"
  $servicePid = $config.ProcessId
  if ($config.State -ne 'Running' -or !$servicePid) { throw 'Expected a running service process.' }
  # Keep a wait handle to this exact instance across Stop, even if SCM
  # reports Stopped before process teardown or a PID is later reused.
  $handle = [VelumF1Access]::Observe($servicePid)
  try {
    $image = Get-CimInstance Win32_Process -Filter "ProcessId=$servicePid"
    if ($image.ExecutablePath -ne $installed) { throw 'Unexpected service process image.' }
    # Record comparable samples on one live daemon. Allocator and socket
    # timing vary between runners, so resource changes are diagnostic only.
    $process = [Diagnostics.Process]::GetProcessById($servicePid)
    try {
      for ($round = 0; $round -le 10; $round++) {
        if ($round -gt 0) { Assert-IdleService -guiTun:$guiTun }
        if ($round % 5 -ne 0) { continue }
        $process.Refresh()
        $sample = "stage=$stage pid=$servicePid idleChecks=$round handles=$($process.HandleCount)" +
          " privateBytes=$($process.PrivateMemorySize64) workingSetBytes=$($process.WorkingSet64)"
        if ([VelumF1Access]::Exited($handle, 0)) { throw 'Service exited during idle checks.' }
        Write-Host "SAMPLE: $sample"
        $checks.Add($sample)
      }
    } finally { $process.Dispose() }
    $current = Get-CimInstance Win32_Service -Filter "Name='Velum'"
    if ($current.ProcessId -ne $servicePid -or $current.State -ne 'Running') {
      throw 'Service changed during idle checks.'
    }
    $service = Get-Service Velum
    try {
      Stop-Service Velum
      $service.WaitForStatus('Stopped', [TimeSpan]::FromSeconds(20))
    } finally { $service.Dispose() }
    if (![VelumF1Access]::Exited($handle, 20000)) { throw "Service process $servicePid survived Stop." }
  } finally { $handle.Dispose() }
  Pass "$stage SCM stopped and daemon PID $servicePid exited"
}

function Get-ConfiguredService([string]$interfaceName, [switch]$stopped, [switch]$guiTun) {
  if (!$stopped) { Assert-IdleService -guiTun:$guiTun }
  $config = Get-CimInstance Win32_Service -Filter "Name='Velum'"
  if ($stopped -and $config.State -ne 'Stopped') { throw 'Expected the configured service to remain stopped.' }
  $arguments = @($installed, '--service', 'run', '--core', $binaries[1], '--token-file', $tokenPath)
  if ($guiTun) {
    if ($interfaceName) { throw 'Packaged GUI must not supply an interface override.' }
    $arguments += @('--tun', '--xray', $binaries[2])
  } else {
    if (!$interfaceName) { throw 'Missing configured interface.' }
    $arguments += @('--xray', $binaries[2], '--interface', $interfaceName)
  }
  $expected = ($arguments | ForEach-Object { if ($_ -match '\s') { '"' + $_ + '"' } else { $_ } }) -join ' '
  if ($config.PathName -cne $expected -or $config.StartMode -ne 'Auto' -or
      (Get-ItemPropertyValue -LiteralPath $serviceKey -Name DelayedAutoStart) -ne 1 -or
      !(Test-Path -LiteralPath $eventSource)) {
    throw 'Unexpected service arguments, automatic startup setting or event source.'
  }
  # Compare the native SCM readback on the same VM without parsing localized labels.
  $controller = Join-Path ([Environment]::SystemDirectory) 'sc.exe'
  $recovery = foreach ($query in 'qfailure', 'qfailureflag') {
    $result = & $controller $query Velum
    if ($LASTEXITCODE -ne 0 -or !$result) { throw "Cannot query SCM $query." }
    $result
  }
  ConvertTo-Json -InputObject ([ordered]@{
    command = $config.PathName; account = $config.StartName; display = $config.DisplayName
    description = $config.Description; recovery = $recovery
  }) -Compress
}

function Assert-RetainedToken([long]$lastWrite) {
  if ([VelumF1Access]::FileId($tokenPath) -cne $tokenId -or
      (Get-Item -LiteralPath $tokenPath -Force).LastWriteTimeUtc.Ticks -ne $lastWrite -or
      (Get-FileHash -LiteralPath $tokenPath -Algorithm SHA256).Hash -cne $hashes[$tokenPath] -or
      (Get-Acl -LiteralPath $tokenPath).Sddl -cne $descriptors[$tokenPath]) {
    throw 'The retained service token was replaced, rewritten or given a different descriptor.'
  }
}

function Assert-UpgradeTree([string]$daemonHash, [bool]$stopped, [hashtable]$engineHashes = $hashes,
                            [ValidateRange(1, 3)][int]$imageCount = 3) {
  $binDir = Join-Path $root 'bin'
  $images = @($binaries[0..($imageCount - 1)])
  foreach ($path in @($root, $binDir) + $images + @($tokenPath)) {
    $item = Get-Item -LiteralPath $path -Force
    if ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) { throw 'Unexpected upgrade reparse point.' }
    $directory = $path -eq $root -or $path -eq $binDir
    if ($item.PSIsContainer -ne $directory) { throw 'Unexpected upgrade object type.' }
    Assert-ACL $path $directory ($path -eq $tokenPath)
    if ((Get-Acl -LiteralPath $path).Sddl -cne $descriptors[$path]) { throw "Descriptor changed during upgrade: $path" }
    if (!$directory) {
      $expected = if ($path -eq $installed) {
        $daemonHash
      } elseif ($path -eq $tokenPath) {
        $hashes[$path]
      } else {
        $engineHashes[$path]
      }
      if ((Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash -cne $expected) {
        throw "Unexpected file content after upgrade: $path"
      }
    }
    if ($stopped) {
      Expect-Denied $path 2
      Expect-Denied $path 0x40000
    }
  }
  if (@(Get-ChildItem -LiteralPath $root -Force).Count -ne 2 -or
      @(Get-ChildItem -LiteralPath $binDir -Force).Count -ne $images.Count) {
    throw 'Unexpected upgrade files or staging remnants.'
  }
  if ($stopped) { Expect-Denied $tokenPath 1 }
  Assert-OutsideUnchanged
}

function Assert-RolledBack {
  # DeleteService can be pending until the service and its handles are gone.
  $deadline = [DateTime]::UtcNow.AddSeconds(30)
  do {
    $registration = Get-CimInstance Win32_Service -Filter "Name='Velum'" -ErrorAction Stop
    $processes = @(Get-CimInstance Win32_Process -Filter "Name='velumd.exe'" -ErrorAction Stop |
      Where-Object { !$_.ExecutablePath -or $_.ExecutablePath -eq $installed })
    if (!$registration -and $processes.Count -eq 0) { return }
    Start-Sleep -Milliseconds 250
  } while ([DateTime]::UtcNow -lt $deadline)
  throw 'SCM registration or service process survived a failed start.'
}

# Only the disposable hosted job exercises the GUI's TUN capability flag.
# Both engines are built from the version-only fixture. No connect request,
# interactive elevation or running tunnel is part of this test.
function Test-PackagedGUIUpdate([string]$binary, [hashtable]$engineHashes, [long]$lastWrite) {
  if (!$DisposableVM -or $env:GITHUB_ACTIONS -cne 'true' -or
      $env:RUNNER_ENVIRONMENT -cne 'github-hosted' -or $env:GITHUB_JOB -cne 'daemon-windows-unit') {
    throw 'Packaged GUI update requires the disposable hosted SCM job.'
  }
  Assert-ServiceAbsent
  if ((Test-Path -LiteralPath $bin) -or (Test-Path -LiteralPath $eventSource) -or
      @(Get-ChildItem -LiteralPath $root -Force).Count -ne 1) {
    throw 'Expected only the retained token before the packaged GUI update.'
  }
  Assert-RetainedToken $lastWrite
  Assert-InstallRefused $foreignGUI $binary $wrongIdentity -corePath '' -xrayPath '' -guiRefusalArgs @('--tun')
  Assert-ServiceAbsent
  Assert-RetainedToken $lastWrite
  Expect-Denied $tokenPath 1

  # No explicit engine paths. Use exactly the arguments constructed before
  # RunAs in windows_service_install.dart, under the runner's actual SID.
  $packageBin = Split-Path -Parent $binary
  foreach ($target in $binaries) {
    $sourceImage = Join-Path $packageBin (Split-Path -Leaf $target)
    $expectedHash = if ($target -eq $installed) { $nextHash } else { $engineHashes[$target] }
    if ((Get-FileHash -LiteralPath $sourceImage -Algorithm SHA256).Hash -cne $expectedHash) {
      throw 'Packaged GUI update requires the verified staged images.'
    }
  }
  $null = & $binary --service $ownGUI --tun 2>&1
  $code = $LASTEXITCODE
  Assert-DesktopData
  if ($code -ne 0) { throw "Packaged GUI install failed with exit code $code." }
  $initial = Get-ConfiguredService -guiTun
  Assert-UpgradeTree $nextHash $false $engineHashes
  Assert-RetainedToken $lastWrite
  Expect-Denied $tokenPath 1
  Assert-InstallRefused $ownGUI $binary $alreadyInstalled -corePath '' -xrayPath '' -guiRefusalArgs @('--tun')
  if ((Get-ConfiguredService -guiTun) -cne $initial) { throw 'Repeat GUI request changed service settings.' }
  Stop-ObservedService 'packaged-gui-update' -guiTun
  Assert-UpgradeTree $nextHash $true $engineHashes
  Assert-RetainedToken $lastWrite
  Start-Service Velum
  $service = Get-Service Velum
  try { $service.WaitForStatus('Running', [TimeSpan]::FromSeconds(20)) } finally { $service.Dispose() }
  if ((Get-ConfiguredService -guiTun) -cne $initial) { throw 'Restart changed GUI service settings.' }
  Assert-RetainedToken $lastWrite
  Assert-DesktopData
  Invoke-Installer 'uninstall' $true $binary
  Assert-ServiceAbsent
  if ((Test-Path -LiteralPath $bin) -or (Test-Path -LiteralPath $eventSource)) {
    throw 'Packaged GUI removal left images or event source behind.'
  }
  Assert-RetainedToken $lastWrite
  Expect-Denied $tokenPath 1
  Pass 'hosted GUI command restored service after removal, original token and ACLs survived restart, TUN capability advertised while disconnected'
}

function Test-ConfiguredUpgrade {
  # A real, stable interface exercises an explicit operator setting, including
  # SCM quoting. The fixture never connects or changes an adapter.
  $loopback = [Net.NetworkInformation.NetworkInterface]::GetAllNetworkInterfaces() |
    Where-Object { $_.NetworkInterfaceType -eq [Net.NetworkInformation.NetworkInterfaceType]::Loopback } |
    Select-Object -First 1
  if (!$loopback.Name) { throw 'The SCM test requires a loopback interface.' }
  $interfaceName = $loopback.Name
  $lastWrite = (Get-Item -LiteralPath $tokenPath -Force).LastWriteTimeUtc.Ticks
  $package = Join-Path $workspace 'Updated package'
  $packageBin = Join-Path $package 'bin'
  $updatedDaemon = Join-Path $packageBin 'velumd.exe'
  $updatedCore = Join-Path $packageBin 'sing-box.exe'
  $updatedXray = Join-Path $packageBin 'xray.exe'
  New-Item -ItemType Directory -Path $package | Out-Null
  try {
    New-Item -ItemType Directory -Path $packageBin | Out-Null
    [IO.File]::Copy($nextDaemon, $updatedDaemon, $false)
    [IO.File]::Copy($nextCore, $updatedCore, $false)
    go build -C $source -mod=readonly -buildvcs=false '-ldflags=-buildid=velum-f1-next-xray' -o $updatedXray ./testdata/f1-core
    if ($LASTEXITCODE -ne 0) { throw 'Inert Xray fixture build failed.' }
    $xrayHash = (Get-FileHash -LiteralPath $updatedXray -Algorithm SHA256).Hash
    if ($xrayHash -in @($nextCoreHash, $hashes[$binaries[2]])) { throw 'Expected a distinct updated Xray image.' }
    $updatedHashes = @{}
    $updatedHashes[$binaries[1]] = $nextCoreHash
    $updatedHashes[$binaries[2]] = $xrayHash

    Invoke-Installer 'install' $true -interfaceName $interfaceName
    $previous = Get-ConfiguredService $interfaceName
    Assert-UpgradeTree ($hashes[$installed]) $false
    # An attempted in-place update omits --interface. It must not reset it.
    Assert-InstallRefused 'install' $updatedDaemon $alreadyInstalled $updatedCore $updatedXray
    # Match the packaged GUI's arguments, including --tun, only with the
    # previous service already running. Neither request may reach Start.
    Assert-InstallRefused $foreignGUI $updatedDaemon $wrongIdentity -corePath '' -xrayPath '' -guiRefusalArgs @('--tun')
    Assert-InstallRefused $ownGUI $updatedDaemon $alreadyInstalled -corePath '' -xrayPath '' -guiRefusalArgs @('--tun')
    if ((Get-ConfiguredService $interfaceName) -cne $previous) { throw 'Refusal changed the configured service.' }
    Pass 'packaged GUI arguments refused in place for different and matching SIDs, original settings and authenticated idle API preserved'
    Invoke-Installer 'uninstall' $true
    Assert-ServiceAbsent
    if ((Test-Path -LiteralPath $bin) -or (Test-Path -LiteralPath $eventSource)) { throw 'Previous package or event source survived removal.' }
    Assert-RetainedToken $lastWrite

    # Temporarily give each inert source a second NTFS name. The real copy
    # step rejects it after publishing the preceding images. Never link an
    # installed file or the original package into the staging directory.
    $published = @()
    $registration = Get-RegistrationSnapshot
    foreach ($engine in @($updatedCore, $updatedXray)) {
      $aliasPath = Join-Path $package 'engine-link.exe'
      $engineId = [VelumF1Access]::FileId($engine)
      New-Item -ItemType HardLink -Path $aliasPath -Target $engine | Out-Null
      try {
        if ([VelumF1Access]::FileId($aliasPath) -cne $engineId) { throw 'Source link fixture failed.' }
        $failure = 'unsafe source executable ' + [regex]::Escape($engine) + ':'
        Invoke-Installer 'install' $false $updatedDaemon $failure -corePath '' -xrayPath '' -interfaceName $interfaceName
        if ([VelumF1Access]::FileId($aliasPath) -cne $engineId -or [VelumF1Access]::FileId($engine) -cne $engineId) {
          throw 'Failed installation changed the linked source.'
        }
      } finally { Remove-Item -LiteralPath $aliasPath }
      Assert-ServiceAbsent
      Assert-RolledBack
      if ((Get-RegistrationSnapshot) -cne $registration) { throw 'Partial update changed SCM or event source.' }
      if ($published.Count -and (Get-TreeSnapshot $published) -cne $priorImages) {
        throw 'Partial retry replaced or rewrote an already verified image.'
      }
      $published += $binaries[$published.Count]
      Assert-UpgradeTree $nextHash $true $updatedHashes -imageCount $published.Count
      Assert-RetainedToken $lastWrite
      $priorImages = Get-TreeSnapshot $published
      Assert-InstallRefused 'install' $daemon 'trusted existing velumd\.exe differs from source'
      Pass "refused linked $(Split-Path $engine -Leaf) source, retained $($published.Count) protected images and token, no service or process left"
    }

    # Exercise sibling discovery from a complete package, as in a ZIP update.
    # The operator must supply the intended interface again after uninstall.
    Invoke-Installer 'install' $true $updatedDaemon -corePath '' -xrayPath '' -interfaceName $interfaceName
    if ((Get-TreeSnapshot $published) -cne $priorImages) { throw 'Matching retry rewrote partial installation files.' }
    if ((Get-ConfiguredService $interfaceName) -cne $previous) { throw 'Upgrade changed the service configuration.' }
    Assert-UpgradeTree $nextHash $false $updatedHashes
    Assert-RetainedToken $lastWrite
    Pass 'complete package upgrade refreshed all three images and retained explicit interface, SCM recovery settings and token'
    Stop-ObservedService 'package-upgrade'
    # Stopping the updated service does not authorize an in-place downgrade.
    # The old package omits --interface and supplies all three older images.
    foreach ($action in @('install', $ownGUI, $foreignGUI)) {
      $reason = if ($action -ceq $foreignGUI) { $wrongIdentity } else { $alreadyInstalled }
      Assert-InstallRefused $action $daemon $reason
      if ((Get-ConfiguredService $interfaceName -stopped) -cne $previous) {
        throw 'Rejected downgrade changed the stopped service configuration.'
      }
    }
    Assert-UpgradeTree $nextHash $true $updatedHashes
    Assert-RetainedToken $lastWrite
    Pass 'stopped updated service refused CLI and GUI downgrades, preserving interface, recovery settings, files and token'
    Start-Service Velum
    (Get-Service Velum).WaitForStatus('Running', [TimeSpan]::FromSeconds(20))
    if ((Get-ConfiguredService $interfaceName) -cne $previous) { throw 'SCM restart changed the service configuration.' }
    Assert-RetainedToken $lastWrite
    Invoke-Installer 'uninstall' $true $updatedDaemon
    Assert-ServiceAbsent
    if ((Test-Path -LiteralPath $bin) -or (Test-Path -LiteralPath $eventSource)) { throw 'Package or event source survived removal.' }
    Assert-RetainedToken $lastWrite
    Expect-Denied $tokenPath 1
    Pass 'updated service restarted with original token, refused missing and wrong tokens, and uninstalled without granting access'

    # Restore the complete previous build only after verified removal. Check
    # its actual SCM configuration and authenticated endpoint before cleanup.
    Invoke-Installer 'install' $true -interfaceName $interfaceName
    if ((Get-ConfiguredService $interfaceName) -cne $previous) { throw 'Restored service configuration differs.' }
    Assert-UpgradeTree ($hashes[$installed]) $false
    Assert-RetainedToken $lastWrite
    Stop-ObservedService 'package-restore'
    Assert-UpgradeTree ($hashes[$installed]) $true
    Invoke-Installer 'uninstall' $true
    Assert-ServiceAbsent
    if ((Test-Path -LiteralPath $bin) -or (Test-Path -LiteralPath $eventSource)) { throw 'Restored package or event source survived removal.' }
    Assert-RetainedToken $lastWrite
    Expect-Denied $tokenPath 1
    Pass 'restored all three previous images with original SCM settings, protected token and authenticated idle API'

    # The last installation was the previous build. Reinstall from the new
    # package through the GUI action only after that old service is gone.
    if ($env:GITHUB_ACTIONS -ceq 'true') {
      Test-PackagedGUIUpdate $updatedDaemon $updatedHashes $lastWrite
    }
  } finally {
    foreach ($path in @($updatedDaemon, $updatedCore, $updatedXray, $packageBin, $package)) {
      if (Test-Path -LiteralPath $path) { Remove-Item -LiteralPath $path }
    }
  }
}

function Remove-EventSourceFixture([string]$expected) {
  Assert-ServiceAbsent
  if ($expected -eq 'absent' -or (Get-EventSourceSnapshot) -cne $expected) {
    throw 'The event source changed. Preserve the disposable VM fixture.'
  }
  # This is the exact key created in the clean CI fixture below. DeleteSubKey
  # refuses a subtree. Never use a recursive registry removal here.
  [Microsoft.Win32.Registry]::LocalMachine.DeleteSubKey('SYSTEM\CurrentControlSet\Services\EventLog\Application\Velum', $true)
  if (Test-Path -LiteralPath $eventSource) { throw 'Event fixture cleanup failed.' }
}

function Test-EventSourceOwnership {
  if ($env:GITHUB_ACTIONS -cne 'true') { return }
  Assert-ServiceAbsent
  if (Test-Path -LiteralPath $eventSource) { throw 'Previous uninstall left a fresh event source.' }
  # Same standard fields as an older alpha or another application. No installer
  # may infer ownership from the name or those three fields.
  New-Item -Path $eventSource | Out-Null
  New-ItemProperty -LiteralPath $eventSource -Name CustomSource -PropertyType DWord -Value 1 | Out-Null
  New-ItemProperty -LiteralPath $eventSource -Name EventMessageFile -PropertyType ExpandString -Value '%SystemRoot%\System32\EventCreate.exe' | Out-Null
  New-ItemProperty -LiteralPath $eventSource -Name TypesSupported -PropertyType DWord -Value 7 | Out-Null
  $legacy = Get-EventSourceSnapshot
  Invoke-Installer 'install' $true
  Assert-IdleService
  if ((Get-EventSourceSnapshot) -cne $legacy) { throw 'Installer adopted an unmarked event source.' }
  Invoke-Installer 'uninstall' $true
  Remove-EventSourceFixture $legacy
  Pass 'install and uninstall preserved a pre-existing, unmarked event source with identical standard values'

  Invoke-Installer 'install' $true
  Assert-IdleService
  [byte[]]$generation = Get-ItemPropertyValue -LiteralPath $eventSource -Name VelumEventSourceV1
  [byte[]]$proof = Get-ItemPropertyValue -LiteralPath $serviceKey -Name VelumEventSourceV1
  if ($generation.Length -ne 16 -or $proof.Length -ne 56 -or
      [Convert]::ToBase64String($generation) -cne [Convert]::ToBase64String($proof, 0, 16)) {
    throw 'Event source is not tied to this service installation.'
  }
  # Keep both markers intact and change just one field after publication.
  Set-ItemProperty -LiteralPath $eventSource -Name TypesSupported -Value 3
  $edited = Get-EventSourceSnapshot
  Invoke-Installer 'uninstall' $true
  Remove-EventSourceFixture $edited
  Pass 'uninstall preserved an event source modified after installation despite matching owner markers'
}

$userName = 'VF1' + [Guid]::NewGuid().ToString('N').Substring(0, 12)
$password = 'F1!aA9' + [Guid]::NewGuid().ToString('N')
$userCreated = $false
$xrayCreated = $false
$workspace = Join-Path (Split-Path $root) ('Velum-F1-SCM-' + [Guid]::NewGuid().ToString('N'))
$ownsRoot = $false
$desktopFixture = $null
try {
  if ($env:GITHUB_ACTIONS -ceq 'true') { $desktopFixture = New-DesktopFixture }
  $user = New-LocalUser -Name $userName -Password (ConvertTo-SecureString $password -AsPlainText -Force) -Description 'Disposable Velum F1 ACL probe'
  $userCreated = $true
  $userSid = $user.SID.Value
  $users = Get-LocalGroup -SID 'S-1-5-32-545'
  if (-not (Get-LocalGroupMember -Group $users.Name | Where-Object { $_.SID.Value -eq $userSid })) {
    Add-LocalGroupMember -Group $users.Name -Member $userName
  }
  New-Item -ItemType Directory -Path $workspace | Out-Null
  Set-Sddl $workspace "O:BAG:BAD:P(A;OICI;FA;;;SY)(A;OICI;FA;;;BA)(A;OICI;FRFX;;;$userSid)"
  $outside = Join-Path $workspace 'sentinel.txt'
  Set-Content -LiteralPath $outside -Value 'outside fixture must never change'
  $outsideHash = (Get-FileHash -LiteralPath $outside).Hash
  $outsideSddl = (Get-Acl -LiteralPath $outside).Sddl
  $control = Join-Path $workspace 'access-control.txt'
  Set-Content -LiteralPath $control -Value 'positive control'
  Set-Sddl $control "O:BAG:BAD:P(A;;FA;;;SY)(A;;FA;;;BA)(A;;FA;;;$userSid)"
  foreach ($access in @(1, 2, 0x10000, 0x40000, 0x80000)) {
    if ([VelumF1Access]::Probe($userName, $password, $userSid, $control, $access) -ne 0) { throw 'Standard-user positive control failed.' }
  }
  Pass 'real standard-user logon, identity, non-admin membership and access positive controls'

  # Use the same inert image under the Xray name; only version output changes.
  $xray = Join-Path (Split-Path $core) 'xray.exe'
  if (Test-Path -LiteralPath $xray) { throw 'Fixture xray destination already exists.' }
  [IO.File]::Copy($core, $xray, $false)
  $xrayCreated = $true
  $ownsRoot = $true
  $installed = Join-Path $root 'bin\velumd.exe'
  $tokenPath = Join-Path $root 'token'
  $binaries = @('velumd.exe', 'sing-box.exe', 'xray.exe') | ForEach-Object { Join-Path $root "bin\$_" }
  $foreignGUI = 'gui-install:' + $userSid
  $ownGUI = 'gui-install:' + $identity.User.Value
  $wrongIdentity = 'GUI service installation requires elevation of the same Windows account'
  $alreadyInstalled = 'service is already installed'
  if ($foreignGUI -ceq $ownGUI) { throw 'Expected two distinct Windows identities.' }
  # Call the daemon directly under the actual runner identity. No RunAs,
  # simulated UAC prompt or service account switch.
  Assert-InstallRefused $foreignGUI $daemon $wrongIdentity
  Assert-InstallRefused 'gui-install:' $daemon 'invalid GUI service installation request'
  Assert-InstallRefused $ownGUI $daemon 'invalid GUI service installation request' -guiRefusalArgs @('--service-account', 'LocalSystem')
  Assert-ServiceAbsent
  if (Test-Path -LiteralPath $root) { throw 'Foreign SID created an installation tree.' }
  Pass 'foreign or missing GUI SID and explicit service account refused before tree, token, SCM or event-source publication'

  Invoke-Installer 'install' $true
  $service = Get-Service Velum
  $service.WaitForStatus('Running', [TimeSpan]::FromSeconds(20))
  $service.Dispose()
  $imageArgument = $(if ($installed.Contains(' ')) { '"' + $installed + '"' } else { $installed })
  $token = (Get-Content -LiteralPath $tokenPath -Raw).Trim()
  $tokenId = [VelumF1Access]::FileId($tokenPath)
  $headers = @{ Authorization = "Bearer $token" }
  Assert-IdleService
  $config = Get-CimInstance Win32_Service -Filter "Name='Velum'"
  Pass 'real SCM install/start under LocalSystem; canonical path; authenticated idle API; no TUN'

  Assert-InstallRefused 'install' $daemon $alreadyInstalled
  Assert-InstallRefused $foreignGUI $daemon $wrongIdentity
  Assert-InstallRefused $ownGUI $daemon $alreadyInstalled
  if ((Get-CimInstance Win32_Service -Filter "Name='Velum'").ProcessId -ne $config.ProcessId) { throw 'Repeat install restarted an existing service.' }
  Assert-IdleService
  Pass 'running service preserved on repeat install, foreign GUI SID veto precedes existing-service check'
  Test-UninstallMismatch $true
  Stop-ObservedService 'initial'
  Test-UninstallMismatch $false
  # Test ACLs with service stopped and installer handles released, so image
  # locking/sharing restrictions cannot masquerade as access denial.
  $hashes = @{}
  $descriptors = @{}
  foreach ($path in @($root, (Join-Path $root 'bin')) + $binaries + @($tokenPath)) {
    $isDirectory = (Get-Item -LiteralPath $path).PSIsContainer
    Assert-ACL $path $isDirectory ($path -eq $tokenPath)
    $descriptors[$path] = (Get-Acl -LiteralPath $path).Sddl
    if (-not $isDirectory) { $hashes[$path] = (Get-FileHash -LiteralPath $path).Hash }
    foreach ($access in @(2, 4, 0x10, 0x100, 0x10000, 0x40000, 0x80000)) { Expect-Denied $path $access }
    if ($isDirectory) { Expect-Denied $path 0x40 }
  }
  Expect-Denied $tokenPath 1
  foreach ($path in $descriptors.Keys) {
    if ((Get-Acl -LiteralPath $path).Sddl -ne $descriptors[$path]) { throw 'Probe altered a descriptor.' }
  }
  foreach ($path in $hashes.Keys) {
    if ((Get-FileHash -LiteralPath $path).Hash -ne $hashes[$path]) { throw 'Probe altered file content.' }
  }
  Pass 'actual protected DACL/owner readback; standard-user write/delete/ACL/owner denial; foreign token read denied'
  $unsafeImage = $binaries[0]
  try {
    $acl = Get-Acl -LiteralPath $unsafeImage
    $acl.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new([Security.Principal.SecurityIdentifier]::new($userSid), 'Modify', 'Allow'))
    Set-Acl -LiteralPath $unsafeImage -AclObject $acl
    $badImageAcl = (Get-Acl -LiteralPath $unsafeImage).Sddl
    Invoke-Installer 'uninstall' $false
    if ((Get-Service Velum).Status -ne 'Stopped' -or (Get-Acl -LiteralPath $unsafeImage).Sddl -ne $badImageAcl -or
        (Get-FileHash -LiteralPath $unsafeImage).Hash -ne $hashes[$unsafeImage]) { throw 'Unsafe uninstall changed service/files.' }
    Pass 'unsafe executable ACL makes uninstall refuse unchanged before SCM deletion'
  } finally { Set-Sddl $unsafeImage $descriptors[$unsafeImage] }
  Start-Service Velum
  (Get-Service Velum).WaitForStatus('Running', [TimeSpan]::FromSeconds(20))
  Pass 'real SCM stop and restart'

  # Same trusted sources, different linker build ID. Never patch a signed
  # executable or fetch another release to manufacture a second version.
  $nextDaemon = Join-Path $workspace 'velum-f1-next.exe'
  $source = (Resolve-Path -LiteralPath (Join-Path $PSScriptRoot '..\daemon')).Path
  go build -C $source -mod=readonly -buildvcs=false '-ldflags=-buildid=velum-f1-next' -o $nextDaemon .
  if ($LASTEXITCODE -ne 0) { throw 'Second daemon build failed.' }
  $nextHash = (Get-FileHash -LiteralPath $nextDaemon -Algorithm SHA256).Hash
  if ($nextHash -eq $hashes[$installed]) { throw 'Upgrade requires a distinct daemon image.' }
  $nextCore = Join-Path $workspace 'velum-f1-next-core.exe'
  go build -C $source -mod=readonly -buildvcs=false '-ldflags=-buildid=velum-f1-next-core' -o $nextCore ./testdata/f1-core
  if ($LASTEXITCODE -ne 0) { throw 'Second inert fixture build failed.' }
  $nextCoreHash = (Get-FileHash -LiteralPath $nextCore -Algorithm SHA256).Hash
  if ($nextCoreHash -in @($hashes[$binaries[1]], $hashes[$binaries[2]])) { throw 'Expected distinct inert engine images.' }
  Pass "distinct daemon builds verified by SHA-256, initial=$($hashes[$installed]) next=$nextHash"
  $beforeUpgrade = Get-CimInstance Win32_Service -Filter "Name='Velum'"
  Assert-InstallRefused 'install' $nextDaemon $alreadyInstalled
  if ((Get-CimInstance Win32_Service -Filter "Name='Velum'").ProcessId -ne $beforeUpgrade.ProcessId) {
    throw 'In-place upgrade replaced the running service.'
  }
  Assert-UpgradeTree ($hashes[$installed]) $false
  Assert-IdleService
  Pass 'changed build refused in place with unchanged PID, binary hashes, token and ACLs'

  Stop-ObservedService 'restart'
  Assert-InstallRefused 'install' $nextDaemon $alreadyInstalled
  Assert-InstallRefused $ownGUI $nextDaemon $alreadyInstalled
  Assert-InstallRefused $foreignGUI $nextDaemon $wrongIdentity
  Assert-UpgradeTree ($hashes[$installed]) $true
  Pass 'stopped service, NTFS identities, contents and DACLs unchanged after rejected CLI and GUI upgrades'
  Start-Service Velum
  (Get-Service Velum).WaitForStatus('Running', [TimeSpan]::FromSeconds(20))
  Assert-IdleService
  Invoke-Installer 'uninstall' $true
  Assert-ServiceAbsent
  if (Test-Path -LiteralPath (Join-Path $root 'bin')) { throw 'Uninstall left binary directory.' }
  Assert-ACL $root $true $false
  Assert-ACL $tokenPath $false $true
  if ((Get-FileHash -LiteralPath $tokenPath).Hash -ne $hashes[$tokenPath]) { throw 'Uninstall changed recovery token.' }
  Pass 'real SCM uninstall removes binaries and retains protected recovery token/root'
  Assert-InstallRefused $foreignGUI $nextDaemon $wrongIdentity
  Assert-ServiceAbsent
  Expect-Denied $tokenPath 1
  Pass 'foreign GUI SID cannot republish binaries or acquire access to the retained token'

  # A valid caller SID does not authorize taking over an incompatible
  # retained token. Temporarily remove only the reader in this VM fixture.
  $lastWrite = (Get-Item -LiteralPath $tokenPath -Force).LastWriteTimeUtc.Ticks
  try {
    $acl = Get-Acl -LiteralPath $tokenPath
    $acl.PurgeAccessRules($identity.User)
    Set-Acl -LiteralPath $tokenPath -AclObject $acl
    $reduced = Get-Acl -LiteralPath $tokenPath
    if ($reduced.GetAccessRules($true, $true, [Security.Principal.SecurityIdentifier]).Count -ne 2) {
      throw 'Cannot prepare retained token without the installer read entry.'
    }
    Assert-InstallRefused $foreignGUI $nextDaemon $wrongIdentity
    Assert-InstallRefused $ownGUI $nextDaemon 'unsafe existing token: unexpected explicit ACEs'
    Assert-InstallRefused 'install' $nextDaemon 'unsafe existing token: unexpected explicit ACEs'
    Assert-ServiceAbsent
    Expect-Denied $tokenPath 1
  } finally { Set-Sddl $tokenPath $descriptors[$tokenPath] }
  Assert-RetainedToken $lastWrite
  Pass 'missing token reader blocked GUI and CLI updates without creating bin, repairing ACLs or registering the service'

  # Hold the daemon's exact API endpoint. The SCM must create the service
  # and attempt startup before this failure occurs. Never send a connect.
  $busy = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, 27841)
  $busy.ExclusiveAddressUse = $true
  try {
    $busy.Start()
    Invoke-Installer 'install' $false $nextDaemon 'service did not reach running state|start verified service'
    Assert-RolledBack
    if (Test-Path -LiteralPath $eventSource) { throw 'Failed startup left an event source behind.' }
    Assert-UpgradeTree $nextHash $true
  } finally { $busy.Stop() }
  Pass 'failed upgrade start removed SCM registration and process, retained protected new files and original token'

  $rollbackTree = Get-TreeSnapshot
  Assert-InstallRefused 'install' $daemon 'trusted existing velumd\.exe differs from source'
  Assert-InstallRefused 'install' $nextDaemon 'trusted existing sing-box\.exe differs from source' $nextCore $xray
  Assert-InstallRefused 'install' $nextDaemon 'trusted existing xray\.exe differs from source' $core $nextCore
  Assert-ServiceAbsent
  Assert-UpgradeTree $nextHash $true
  Pass 'individual daemon, sing-box and Xray mismatches after rollback leave all verified files in place'

  # With --xray omitted, the daemon looks for xray.exe beside sing-box.
  # Keep both other images identical and provide no companion in the source.
  # A retry must not silently activate the leftover ProgramData copy.
  $coreOnly = Join-Path $workspace 'sing-box.exe'
  [IO.File]::Copy($core, $coreOnly, $false)
  try {
    if ((Test-Path -LiteralPath (Join-Path $workspace 'xray.exe')) -or
        (Get-FileHash -LiteralPath $coreOnly -Algorithm SHA256).Hash -cne $hashes[$binaries[1]]) {
      throw 'Expected an unchanged sing-box fixture without an adjacent Xray.'
    }
    Assert-InstallRefused 'install' $nextDaemon 'trusted existing xray\.exe is absent from source' -corePath $coreOnly -xrayPath ''
    Assert-ServiceAbsent
    Assert-UpgradeTree $nextHash $true
  } finally { Remove-Item -LiteralPath $coreOnly }
  Pass 'retry without Xray refused before registration, verified companion and original token preserved'

  Invoke-Installer 'install' $true $nextDaemon
  if ((Get-TreeSnapshot) -cne $rollbackTree) { throw 'Matching retry rewrote verified installation objects.' }
  Assert-IdleService
  Assert-UpgradeTree $nextHash $false
  Stop-ObservedService 'rollback-retry'
  Assert-UpgradeTree $nextHash $true
  Pass 'retry of changed build started with original token, exact DACLs and standard-user denial'
  Invoke-Installer 'uninstall' $true $nextDaemon
  Assert-ServiceAbsent
  if (Test-Path -LiteralPath (Join-Path $root 'bin')) { throw 'Upgraded binaries survived uninstall.' }
  Assert-ACL $tokenPath $false $true
  if ((Get-FileHash -LiteralPath $tokenPath).Hash -ne $hashes[$tokenPath]) { throw 'Updated uninstall changed token.' }

  # The same two images must work once explicit removal has cleared the
  # previous companion. Do not silently drop all companion-free packages.
  [IO.File]::Copy($core, $coreOnly, $false)
  try {
    Invoke-Installer 'install' $true $nextDaemon -corePath $coreOnly -xrayPath ''
    Assert-IdleService -withXray $false
    Assert-UpgradeTree $nextHash $false -imageCount 2
    $coreService = Get-CimInstance Win32_Service -Filter "Name='Velum'"
    if ($coreService.PathName -match '(^|\s)--xray(\s|$)' -or (Test-Path -LiteralPath $binaries[2])) {
      throw 'Companion-free service kept an unexpected Xray argument or file.'
    }
    Invoke-Installer 'uninstall' $true $nextDaemon
    Assert-ServiceAbsent
    if (Test-Path -LiteralPath (Join-Path $root 'bin')) { throw 'Companion-free binaries survived removal.' }
  } finally { Remove-Item -LiteralPath $coreOnly }
  Pass 'same daemon and core can install without Xray after explicit removal, original token authenticates'

  # Each mutation is administrator-created inside this run's fresh tree only.
  # Refusal must preserve the unsafe fixture, not silently repair/remove it.
  foreach ($path in @($root, $tokenPath)) {
    $original = (Get-Acl -LiteralPath $path).Sddl
    try {
      $acl = Get-Acl -LiteralPath $path
      $acl.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new([Security.Principal.SecurityIdentifier]::new($userSid), 'Modify', 'Allow'))
      Set-Acl -LiteralPath $path -AclObject $acl
      $bad = (Get-Acl -LiteralPath $path).Sddl
      Assert-InstallRefused 'install' $daemon 'unsafe existing'
      Assert-ServiceAbsent
      if ((Get-Acl -LiteralPath $path).Sddl -ne $bad) { throw 'Unsafe ACL was changed by refused install.' }
      Assert-OutsideUnchanged
      Pass "unsafe ACL install refusal unchanged: $path"
    } finally { Set-Sddl $path $original }
  }
  $bin = Join-Path $root 'bin'
  if (Test-Path -LiteralPath $bin) { throw 'Rejected install created the bin directory.' }
  try {
    New-Item -ItemType Directory -Path $bin | Out-Null
    Set-Sddl $bin $descriptors[$bin]
    [IO.File]::Copy($daemon, $installed, $false)
    Set-Sddl $installed $descriptors[$installed]
    $acl = Get-Acl -LiteralPath $installed
    $acl.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new([Security.Principal.SecurityIdentifier]::new($userSid), 'Modify', 'Allow'))
    Set-Acl -LiteralPath $installed -AclObject $acl
    $bad = (Get-Acl -LiteralPath $installed).Sddl
    $before = (Get-FileHash -LiteralPath $installed).Hash
    Invoke-Installer 'install' $false
    Assert-ServiceAbsent
    if ((Get-Acl -LiteralPath $installed).Sddl -ne $bad -or (Get-FileHash -LiteralPath $installed).Hash -ne $before) { throw 'Unsafe binary was modified.' }
    Assert-OutsideUnchanged
    Pass 'writable executable install refusal; no registration/start or file replacement'
  } finally {
    # Explicitly remove this test-created fixture, never a pre-existing object.
    if (Test-Path -LiteralPath $installed) { Remove-Item -LiteralPath $installed }
    if (Test-Path -LiteralPath $bin) { Remove-Item -LiteralPath $bin }
  }
  try {
    New-Item -ItemType Junction -Path $bin -Target $workspace | Out-Null
    Invoke-Installer 'install' $false
    Assert-ServiceAbsent
    if (-not ((Get-Item -LiteralPath $bin).Attributes -band [IO.FileAttributes]::ReparsePoint)) { throw 'Junction was modified.' }
    Assert-OutsideUnchanged
    Pass 'junction install refusal; no SCM registration; foreign target content/descriptor unchanged'
  } finally {
    if (Test-Path -LiteralPath $bin) { [IO.Directory]::Delete($bin) }
  }
  Invoke-Installer $ownGUI $true
  (Get-Service Velum).WaitForStatus('Running', [TimeSpan]::FromSeconds(20))
  Assert-IdleService
  Assert-UpgradeTree ($hashes[$installed]) $false
  if ([VelumF1Access]::FileId($tokenPath) -cne $tokenId) { throw 'Service upgrade replaced the retained token file.' }
  Pass 'same-SID GUI action restored original build after explicit uninstall, original token file still authenticates'
  Invoke-Installer 'uninstall' $true
  Assert-ServiceAbsent
  Test-ConfiguredUpgrade
  Test-EventSourceOwnership
  Assert-OutsideUnchanged
  if ($desktopFixture) {
    Assert-DesktopData
    # Delete only the unchanged fixtures after all operations succeeded.
    # Leave unexpected contents for VM disposal, never recursively delete.
    $dir, $profiles, $backup = $desktopFixture.paths
    [IO.File]::Delete($profiles)
    [IO.File]::Delete($backup)
    [IO.Directory]::Delete($dir)
    if ($desktopFixture.createdParent) { [IO.Directory]::Delete($desktopFixture.ancestors[1]) }
    Pass 'desktop profiles and proxy journal retained file IDs, timestamps, bytes and ACLs through refusals, failed start, retry, upgrade, downgrade and removal'
  }
} finally {
  # Only this clean VM's newly created service/tree/account may be cleaned.
  # Unknown children/reparse points cause refusal rather than recursive deletion.
  if ($ownsRoot) {
    if (Get-Service Velum -ErrorAction SilentlyContinue) {
      Invoke-Installer 'uninstall' $true
    }
    if (Test-Path -LiteralPath $root) {
      if ((Get-Item -LiteralPath $root).Attributes -band [IO.FileAttributes]::ReparsePoint) { throw 'Cleanup refuses redirected root.' }
      $remaining = @(Get-ChildItem -LiteralPath $root -Force)
      if (@($remaining | Where-Object { $_.Name -ne 'token' -or $_.PSIsContainer -or ($_.Attributes -band [IO.FileAttributes]::ReparsePoint) }).Count -ne 0) {
        throw 'Unexpected service remnants; preserve VM for investigation.'
      }
      Remove-Item -LiteralPath (Join-Path $root 'token') -ErrorAction SilentlyContinue
      Remove-Item -LiteralPath $root
    }
  }
  if ($userCreated) { Remove-LocalUser -Name $userName }
  $password = $null
  if (Test-Path -LiteralPath $workspace) {
    foreach ($name in @('sentinel.txt', 'access-control.txt', 'velum-f1-next.exe', 'velum-f1-next-core.exe')) {
      $path = Join-Path $workspace $name
      if (Test-Path -LiteralPath $path) { Remove-Item -LiteralPath $path }
    }
    Remove-Item -LiteralPath $workspace
  }
  if ($xrayCreated -and (Test-Path -LiteralPath $xray)) { Remove-Item -LiteralPath $xray }
}
Assert-ServiceAbsent
if ((Test-Path -LiteralPath $root) -or (Get-LocalUser -Name $userName -ErrorAction SilentlyContinue) -or (Test-Path -LiteralPath $workspace)) { throw 'Incomplete test cleanup.' }
Pass 'SCM, canonical tree, foreign sentinel sandbox and disposable account cleanup verified'
$checks | ConvertTo-Json | Set-Content -LiteralPath (Join-Path $env:RUNNER_TEMP 'velum-f1-scm-results.json')
Write-Host 'SCM/ACL runtime checks passed. No connect request, real VPN engine or TUN was used.'
