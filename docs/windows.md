# Velum on Windows

Velum ships a Flutter desktop GUI and a privileged Windows service that owns
`sing-box`, the optional Xray companion, the loopback REST API and the TUN
adapter. The GUI never runs with permanent administrator rights.

## Быстрый старт для Windows 11

1. Сверьте SHA-256 архива с опубликованной суммой сборки командой
   `Get-FileHash .\velum-windows-x64.zip -Algorithm SHA256`.
   Распакуйте весь архив и запустите `velum.exe` обычным способом.
2. Для первой установки откройте справку режима подключения и нажмите
   «Установить службу». Подтвердите UAC под той же учётной записью.
   Если Windows требует данные другого пользователя, отмените запрос.
   После установки нажмите «Проверить доступ», если кнопка видна.
   Если окно уже закрыли, откройте его снова и нажмите «Проверить службу».
   Эта кнопка проверяет доступ к установленной службе без повторной
   установки и запроса UAC.
3. В «Серверах» добавьте подписку или ссылку на сервер. Выберите сервер
   и режим TUN. Для первой проверки используйте профиль
   без исключений и прямых правил. Подключитесь и проверьте внешний IP
   на знакомом вам сайте. Сравните его с ожидаемым адресом выхода прокси.
4. В обычной сборке TUN правила процессов пока недоступны. Если служба
   не подтверждает проверку владельца UDP-порта, Velum сохраняет правила
   и отклоняет такое подключение. Для проверки самого туннеля выберите
   профиль без правил процессов или оставьте «Обход» в настройках подписки.
   Прямые правила провайдера при этом сохраняют силу.
5. Если сборка поддерживает [маршруты приложений](windows-owner-lab.md),
   проверьте [лаунчер и игру](epic-games-windows.md#быстрая-проверка-игры)
   по отдельности. После проверки отключитесь
   и убедитесь, что обычный доступ к сети восстановился.

## Layout

```
Velum\
  velum.exe              Flutter GUI
  bin\
    velumd.exe           service host and HTTP API
    sing-box.exe         pinned core 1.12.12
    xray.exe             optional XHTTP companion
    LICENSE.*            third-party notices
  README-WINDOWS.txt
```

The service installer publishes `velumd.exe`, `sing-box.exe` and `xray.exe` into
the system Known Folder ProgramData directory, under `Velum\bin`. The installer
does not use the `ProgramData` environment variable for privileged destinations.
Local NTFS is required. Reparse points, unsafe ancestors, unexpected children,
hard-linked files and pre-existing objects outside the controlled owner/DACL
policy cause refusal without automatic ACL repair or overwrite.

The elevated installer looks for the default core next to the installer and
the optional Xray next to that core. It does not search PATH. Explicit
`--core` and `--xray` sources must be absolute. If the previous attempt left
a verified Xray in ProgramData, a package without that companion cannot
complete the retry. Use the same complete package for recovery. The running
service uses the paths registered with SCM and never discovers an omitted
companion or token in the environment.

**F1 has partial native Windows validation; it is not marked fully closed.**
Hosted Windows Server 2025 passed NTFS, real SCM lifecycle and standard-user
access checks with version-only inert core fixtures, without VPN/TUN. The full
negative matrix and packaged GUI/UAC flow remain pending. See the
[security design and disposable Windows 11 validation procedure](windows-service-acl.md).

## Installation

From an elevated PowerShell window in a source checkout:

```powershell
.\scripts\install-windows-service.ps1 -Action install
```

In a packaged build the same action is available directly:

```powershell
.\bin\velumd.exe --service install --tun
```

In the GUI, open the connection mode help and press `Установить службу`.
The helper reads the current user's SID before requesting elevation with
`Start-Process -Verb RunAs`. It passes `--service gui-install:<SID> --tun`
to `velumd.exe`. Use the same Windows account for consent. See the
[identity check and remaining UAC tests](#gui-elevation-and-token-ownership-f12).

The service is registered as `Velum`, starts automatically with a delayed start,
and accepts Stop and Shutdown from the Service Control Manager. Recovery actions
restart it after 5 s, then 15 s, then 60 s, and the failure counter resets after
one hour. Recovery also applies to non-zero service exits, not only crashes.

Removal:

```powershell
.\scripts\install-windows-service.ps1 -Action uninstall
```

In a packaged build:

```powershell
.\bin\velumd.exe --service uninstall
```

The token and user profiles are kept. Uninstall validates the known tree before
opening SCM. Before stopping the service it checks the own-process service type,
display name, description, account presence and absence of dependencies or a
load order group. The command must match the installer format and refer to
the verified daemon, core, token and optional Xray. Previous installations with
the same format can be removed even if their selected adapter is gone.

The uninstaller rechecks the configuration on the same SCM handle immediately
before deletion. A mismatch or failed read preserves the registration, event
source and files for administrator review. A service already stopped during
removal stays stopped. After successful SCM deletion only verified binaries
and an empty bin directory are removed. There is no recursive traversal.
These checks cannot distinguish an exact copy of a valid registration.
Avoid concurrent administrative edits because SCM checks and changes are
separate operations.

## Application event source

The installer creates `EventLog\Application\Velum` only after SCM reports
`Running`. A failed startup leaves no new source to roll back. Very early
events may lack a message description. Event source setup is optional.
Failure is logged and a running service stays installed.

Existing sources, including unmarked sources from older alphas, are left
alone. A new source gets the three standard EventCreate values and a random
16-byte `VelumEventSourceV1` value. The installer stores the same identifier,
the source's last write time and a digest of its owner, group and DACL in
the corresponding service registry entry. It does not change registry ACLs.

Uninstall reads that record before requesting SCM deletion. After SCM accepts
the request, it checks the source again and deletes only a matching key with
the expected value types, exact contents and no subkeys. Missing evidence,
changed metadata or a failed check produces a warning and leaves the source
alone. Partial setup can also leave a key for administrator inspection.
Avoid concurrent registry edits during removal. The final check and deletion
are separate operations and assume trusted administrators and SYSTEM.
Older uninstallers may remove a same-named source without checking ownership.
If another application uses it, have an administrator review the source before
running an older uninstaller.

## Updating an installed service

Use the same Windows account and a trusted, complete package. Disconnect
Velum and quit the GUI. Keep the previous matching package until verification
succeeds. The installer refuses an existing service even if it is stopped.
Record the intended installation options before removal. Uninstall deletes
the SCM registration, so the new installation needs the intended options
again, including `--interface` if you selected a specific adapter. The
retained token authenticates the GUI. It does not store service settings.

Before recreating `bin`, the installer checks that the retained root and token
still have the exact permissions for the installing account. A mismatch stops
the update. Retry under the original account or have an administrator inspect
the installation. Do not copy the token or grant access to another account.

1. Uninstall using the previous package. If the operation fails, stop and
   investigate. The protected token and profile data should be retained.
2. Install from the new package with the intended mode. Confirm that the
   service runs and the GUI authenticates using the retained token. Test the
   intended connection only after those checks succeed.
3. If startup fails after registration, the installer attempts to disable,
   stop and delete the new SCM entry. The verified new files can remain.
   Check the Windows event log and service state. Once the service is absent
   and the cause has been resolved, retry the same verified package.
   [SCM deletion](https://learn.microsoft.com/en-us/windows/win32/api/winsvc/nf-winsvc-deleteservice)
   can wait for open service handles. A failed rollback requires administrator
   diagnosis.
4. To return to the previous version after an upgrade, uninstall the verified
   new service first. Then reinstall the old package and check authentication
   again. No automatic binary rollback is provided. If a failed installation
   left files without a service and the matching package cannot be retried,
   preserve the directory for investigation. Do not loosen permissions or
   force replacement.

The [disposable SCM test](../scripts/test-windows-service-scm.ps1) builds
distinct daemon and version-only engine images from the same commit using
different linker build IDs. In GitHub Actions it runs in the hosted x64
Windows security job. It refuses an existing service, installation directory
or event source. The test requires the following results.

- Both running and stopped services reject in-place updates. The script compares
  service state, PID, account, startup mode and command line. It also checks
  NTFS file IDs, last write times, SHA-256 values, owner and protected DACLs.
- In GitHub Actions a changed display name must prevent uninstall from stopping
  the running service. Changing the stopped service's image to the protected
  inert core must prevent deletion. The test restores each field before
  proceeding and never starts the altered command.
- After uninstall the test occupies the loopback API port to force startup
  failure. The SCM entry, process and new event source must be absent. With the
  verified files still present, changing only the daemon, sing-box or Xray must fail
  at that file. A package that omits an existing Xray must also be refused
  before registration. Retrying matching binaries must reuse the existing files.
  After explicit removal the same daemon and sing-box must start without
  Xray, with no companion image, SCM argument or API availability flag set.
- The original service can be restored after explicit removal. Both builds
  must authenticate with the original token and reject missing and incorrect
  tokens.
- A separate update discovers both engines beside `velumd.exe` in a staged
  package. The test adds a temporary hard link first to the sing-box source
  and then to the Xray source. Each attempt must fail at the linked file,
  leaving only the earlier verified images and the protected token. No
  service registration, daemon process or event source may remain. The
  previous package must refuse to overwrite either partial installation.
  After the links are removed, the matching package must reuse the published
  files and complete the update.
- After restarting and uninstalling the complete update, the test reinstalls
  all three original images and checks their hashes and permissions. It supplies
  the same loopback interface to each installation and compares the full command
  line, service account, delayed automatic startup and SCM recovery settings
  across the update, restart and return to the original build. It checks API
  authentication and the token file's identity, modification time, contents
  and security descriptor through final removal.
- Normal removal must delete the fresh event source. In GitHub Actions the
  script also supplies an unmarked source with identical EventCreate values
  and separately edits a marked source after installation. Both must survive
  uninstall unchanged before the script removes its own test fixtures.

The `windows-service-scm-results` artifact records successful checks for the
tested commit. In the hosted job a separate [GUI update case](#gui-elevation-and-token-ownership-f12)
requires a successful installation with `--tun`. Both engines can only
answer version queries. The script sends only idle status requests and
checks that the desktop profile store and proxy journal retain their
original contents and permissions. It does not test migration between
released versions, interactive UAC, timed crash recovery, tunnel traffic
or a live VPN.

## Service account and token

The default account is `LocalSystem`. This is deliberate: loading the Wintun
driver, creating the adapter and changing routes requires privileges that
`LocalService` and `NetworkService` do not have. `--service-account` allows an
operator to provide a different account, but that account must then be granted
the same network privileges and read access to the token.

The service token lives in the system Known Folder `ProgramData\Velum\token`.
External `--token-file` destinations are refused by service installation. Newly
created objects receive owner BUILTIN\Administrators and a complete protected
DACL. The actual owner/DACL are read back through handles before SCM registration
and again before starting the service. Token grants are:

- `NT AUTHORITY\SYSTEM`: full control
- `BUILTIN\Administrators`: full control
- the elevated installing identity: read

Directories/binaries grant that identity read/execute; no other ACEs are accepted.
An existing verified binary is reused only if its SHA-256 matches the held source
file; differing binaries require uninstall first. New files are written to
exclusive staging objects and renamed without replacement. Partial failures
before registration leave no registered service and only already verified
published files. A safe retry can reuse those files. A process crash may leave
an unknown staging file, which is preserved and causes subsequent refusal.

Legacy installations with a different owner/DACL are intentionally not silently
migrated. Do not solve refusal by recursively resetting permissions or deleting
links. Inspect the original audit finding and the VM migration checklist first.
Token delegation to another GUI identity and source-package authenticity are
outside this F1 change. F12 and F13 were not independently evaluated or closed.

The REST API keeps Bearer authentication and binds only to `127.0.0.1:27841`.
There is no remote listener and no unauthenticated administrative endpoint.

## TUN and routing

The Windows TUN inbound uses:

- adapter name `Velum`
- MTU 1500 unless the user chose another value
- IPv4 `172.28.0.1/30`
- IPv6 `fdfe:7665:6c75::1/126` unless disabled
- `auto_route: true`
- `strict_route: true`

`strict_route` is supported by sing-box 1.12.12 on Windows. It marks unsupported
networks unreachable and limits DNS leaks caused by Windows multi-homed
resolution. Earlier builds disabled it without evidence; that workaround was
removed.

Loop prevention:

- `route.auto_detect_interface` binds sing-box outbound sockets to the current
  physical adapter.
- The resolved VPN endpoint is added to `route_exclude_address`, so neither
  sing-box nor the Xray companion can send its own transport back into TUN.
- The Xray companion also receives `sockopt.interface` when an interface is
  known.
- The Xray bridge to sing-box uses loopback and an explicit loopback bind.

On service stop the daemon terminates the whole child job. As a safety net it
removes only the four routes that `auto_route` creates on the `Velum` adapter
and resets DNS on that adapter. Physical adapters are never modified.

If the explicitly selected outbound interface disappears, the daemon stops the
engine, reports an error and uses the existing reconnect policy.

## Process lifetime

F13 previously attached each engine after its first instructions could run.
Service and console startup now assign the daemon to an unnamed, non-inheritable
[Job Object](https://learn.microsoft.com/en-us/windows/win32/procthread/job-objects)
before any engine command. Windows associates newly created children with that
job at creation. No breakaway flags are enabled. If the enclosing job prevents
assignment, startup fails. The kernel closes the daemon's sole job handle at
process exit. `JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE` terminates descendants.
The SCM mutex still prevents duplicate services.

`TestServiceJobInheritance` exercises this with a disposable child process
and abrupt daemon termination. A result for the helper does not establish
cleanup of Wintun, routes or DNS on Windows 11.

## GUI states

The connection screen reports four separate values:

- service availability
- VPN engine state
- active connection mode
- selected server and measured latency

With a running daemon and core the GUI displays `Ядро запущено`.
`Соединение проверено` requires a successful HTTPS check of the current
session and expires after 60 seconds. A pending attempt can be cancelled
even if the local profile list is empty. TUN initialization failures are API
errors. An active listener alone does not establish internet access.

For [source-specific rules](adr/0009-subscription-policy.md) update both the
desktop application and the installed service. The GUI checks the provider
and rule digest reported by the running service. A server URI alone cannot
identify which provider supplied the active policy.

## Verification status

Automated on Linux:

- `go test ./...`, `go vet ./...`
- Windows cross-build `GOOS=windows GOARCH=amd64`
- Windows cross-vet
- generated Windows TUN config validated by the pinned sing-box core
- `flutter analyze`, `flutter test`

Verified on a disposable hosted Windows Server 2025 VM:

- real daemon SCM install/start/stop/restart/uninstall as LocalSystem, idle API
- exact owner/protected DACL readback and actual standard-user access denial
- foreign-user Bearer token read denial and unauthenticated API rejection
- unsafe root/token/executable ACL and junction install refusal, unsafe uninstall
- corrected-fixture retry and test resource cleanup

These checks use version-only inert sing-box/Xray substitutes. See the
[recorded evidence and remaining matrix](windows-service-acl.md).

Separate [Windows runtime tests](windows-runtime.md) passed on hosted x64 VMs.
HTTP crossed a real Wintun adapter on an isolated subnet with auto_route and
strict_route disabled. The proxy test checked child cleanup after daemon death.
The tests ran independently of the SCM fixture.

The GUI now shows installer errors, blocks duplicate requests and verifies
a fresh authenticated status with `serviceMode=windows-service` and
`tunAllowed=true`. Retrying the status check does not repeat elevation.
The dialog tests simulate UAC and API replies. Interactive validation of the
[same-account check](#gui-elevation-and-token-ownership-f12) remains open.

Not verified on Windows 11:

- Full-tunnel Wintun routing, strict_route, IPv6 and WFP
- Windows route and DNS restoration after a forced engine crash
- Service Control Manager crash recovery timing
- UAC install flow from a packaged GUI
- proxy mode against a live provider
- interaction with third-party VPN adapters and Windows Filtering Platform


## GUI elevation and token ownership (F12)

Before [RunAs](https://learn.microsoft.com/en-us/windows/security/application-security/application-control/user-account-control/how-it-works),
the GUI helper reads its [WindowsIdentity](https://learn.microsoft.com/en-us/dotnet/api/system.security.principal.windowsidentity.getcurrent?view=netframework-4.8.1)
and passes the caller's SID in the distinct action `--service gui-install:<SID>`.
The elevated daemon obtains its process token user independently. A missing SID,
a different identity, a failed lookup or a custom service account vetoes that
action before setup, file creation and SCM operations. The supplied value never
selects a token reader. The ACL policy still derives the reader from the
installer token. Older daemons reject this unknown action.

For a different caller and installer account, the daemon returns the
application-defined Windows exit code `0x20564C01`. The GUI explains that
consent must come from the current user and suggests the local proxy for
configured applications if elevation is unavailable. It never asks users
to run the GUI as administrator. Invalid arguments, SID lookup failures and
other setup errors do not report an account mismatch.

When the launch exception exposes Win32 `ERROR_CANCELLED` (1223), the
PowerShell helper returns `0x20564C02` for cancellation. A numeric installer
exit of 1223 is not a launch exception. If PowerShell drops the native
error, or an older installer returns 1, the GUI keeps the generic
cancellation or failure message and exit code. No localized exception
text, SID or token is needed to select the message.

This check prevents accidental installation under another account through
the updated GUI. It cannot authenticate a GUI to a malicious administrator,
secure the distribution directory, delegate to a standard user or protect the
old GUI and explicit administrative `--service install` command. Use a matched,
trusted package. F12 remains open pending interactive evidence.

On Windows, `windows_service_install_test.dart` runs the Flutter-generated
script in Windows PowerShell with a stand-in for `Start-Process`. It checks
the current caller SID, Unicode executable path, launch options and a single
launch attempt. The helper must forward a numeric installer exit code and
report failure if the launch throws or no exit code is available. These
simulated outcomes do not exercise an interactive UAC prompt.

The SCM test calls `gui-install:<SID>` directly under the elevated runner's
process token. It supplies the SID of a temporary standard account on a
clean VM, with an existing service running and stopped, and after uninstall
with the recovery token retained. Each case must return `0x20564C01` and the identity error
without changing the installation tree or SCM state. A missing SID or an
explicit service account must also fail on a clean VM.

The staged update uses the GUI's exact `--service gui-install:<SID> --tun`
arguments with the original service running. The foreign SID must fail at
the account check. The matching SID must reach the existing-service check.
The test compares the PID, registration, recovery settings, files and token,
then checks the idle API with the original credentials. After removal, the
test also uses a token whose DACL lacks the installer's read entry. Even a
matching caller must leave that token untouched and `bin` absent. The
fixture restores the original permissions and checks the token again.

After the previous build has been restored and explicitly uninstalled,
the hosted SCM job retries the staged package with the exact GUI arguments.
It first requires an unchanged refusal for the foreign SID. The original
installer's SID must then succeed with both adjacent engines. The test
checks the registered command, delayed automatic startup, file hashes and
permissions. A repeat install must leave the running service unchanged.
Before and after a stop and restart, the original Bearer header must return
`serviceMode=windows-service`, `tunAllowed=true`, `state=disconnected`,
`engineState=stopped` and `connectionPending=false`. Missing or incorrect
credentials must return HTTP 401. The token must retain its file ID, last
write time, contents and security descriptor through final removal.

This new hosted case awaits Windows runtime confirmation. It invokes the
daemon directly with inert engines. It cannot establish GUI authentication
without elevation, consent behavior or a working TUN connection.

On a clean disposable Windows 11 snapshot, record service absence and the
initial state of ProgramData/Velum without reading token contents. Test UAC
cancellation and then supply another administrator's credentials from a
standard account. Require a cancellation or generic failure for the first
case and `В UAC выбрана другая учётная запись` for the second. Both must
leave the service absent and create no installation files. The new exit
codes and interactive messages still need Windows runtime confirmation.
Separately test consent from a split-token administrator. Require one prompt,
a running service, an authenticated GUI status, and access denied to a second
ordinary account. Repeat the status check without elevation.

For an update, start from a snapshot just after a successful uninstall.
Record the retained token's file ID, last write time and security descriptor.
Confirm `bin` and the service are absent. Repeat cancellation and alternate
credentials from the new package. Both must leave those observations
unchanged. Then consent as the original installer and verify authenticated
GUI status without elevation. Revert the VM between independent cases.
The native `TestServiceGUIProcessIdentity` unit test compares a real process
SID with a synthetic mismatch and never invokes the installer.

### Read-only package and service checkpoints

Use a disposable, offline Windows 11 x64 VM with a clean GUI profile and
the complete release ZIP. Keep the ZIP outside the empty directory used
for extraction. Obtain its SHA-256 from independently trusted build evidence.
Use the verifier from a trusted source checkout on the same revision as the
package. It is not part of the ZIP. Use a normal PowerShell window under
the account being tested, with Python 3.11 or later already installed.
Keep the checkout, ZIP and unpacked directory on local fixed drives without
links or concurrent writers. Do not set a token override or import profiles.

From the checkout, set the three values once per shell. Use absolute paths.

```powershell
$zip = 'C:\Lab\velum-windows-x64.zip'
$folder = 'C:\Lab\Velum'
$sha = '<trusted 64-digit SHA-256 of the ZIP>'
python -IB scripts/verify-windows-f12.py clean $zip $folder $sha
```

Continue only on exit code zero. Repeat the command with the stage in the
table, keeping all other arguments fixed. Launch the verified GUI normally
from that shell for the manual steps. Never elevate the verifier.

| Stage | When to run | Required observation |
| --- | --- | --- |
| `clean` | Before launch and after each cancelled or alternate-account attempt on a clean snapshot | No Velum service or service directory |
| `installed` | After same-account consent and again after the GUI status retry | Running own-process service, default LocalSystem registration with delayed automatic startup and the GUI command, matching daemon and engines, token can be opened for reading |
| `denied` | Between two successful `installed` checks, from a second ordinary account with access to the test package | Service still running with the same expected configuration, token open returns Windows access denied |
| `retained` | From the original installer account on the post-uninstall snapshot, before and after each refused update | Service absent, only the readable token remains in the service directory |

Every stage hashes the ZIP before parsing it and compares the full unpacked
file list and file contents to that ZIP. The script queries local SCM status
and reads registration values when running. The access probe opens and closes
a handle without reading token bytes. It tests the shell account. It cannot
establish which account launched the GUI, prove GUI authentication or confirm
that retained token metadata stayed unchanged. Compare that metadata locally
as described above. A missing file, sharing error or inconclusive check does
not count as access denial.

Keep the successful JSON lines with the build revision, case, prompt count,
GUI result and status-retry outcome. Record only whether retained metadata
matched. Omit paths, identifiers, credentials, screenshots and raw logs.
An error result blocks that checkpoint. The verifier never starts the GUI,
requests elevation, changes service state or contacts the API. These checks
alone do not close F12.
