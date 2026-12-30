import 'dart:convert';

// Application-defined Windows codes (bit 29). The first comes from velumd,
// the second only from the PowerShell launch wrapper.
const _accountMismatch = 0x20564C01;
const _launchCancelled = 0x20564C02;

FormatException windowsServiceInstallError(int exitCode) => switch (exitCode) {
  _accountMismatch => const FormatException(
    'В UAC выбрана другая учётная запись. Установка остановлена. '
    'Подтвердите запрос от имени текущего пользователя Windows. '
    'Без повышения прав доступен «Локальный прокси» для настроенных приложений.',
  ),
  _launchCancelled => const FormatException(
    'Запрос UAC отменён. Установка службы не началась.',
  ),
  _ => FormatException(
    'Установка службы отменена или завершилась с ошибкой (код $exitCode). '
    'Для UAC нужна та же учётная запись Windows. '
    'Проверьте подтверждение и журнал Windows.',
  ),
};

// Capture the unelevated caller before RunAs. The elevated daemon compares
// this SID with its own token and never grants access based on the argument.
String windowsServiceInstallScript(String executable) =>
    "\$ErrorActionPreference = 'Stop'\n"
    "\$sid = [System.Security.Principal.WindowsIdentity]::GetCurrent().User.Value\n"
    "if (\$sid -cnotmatch '^S-1-[0-9]+(-[0-9]+)+\$') { exit 1 }\n"
    "\$arguments = '--service gui-install:' + \$sid + ' --tun'\n"
    "\$exe = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String('"
    "${base64Encode(utf8.encode(executable))}'))\n"
    "try {\n"
    "\$process = Start-Process -FilePath \$exe "
    "-ArgumentList \$arguments -Verb RunAs -PassThru -Wait -WindowStyle Hidden\n"
    "} catch {\n"
    "  \$cause = \$_.Exception.GetBaseException()\n"
    "  if (\$cause -is [ComponentModel.Win32Exception] -and "
    "\$cause.NativeErrorCode -eq 1223) { exit $_launchCancelled }\n"
    "  exit 1\n"
    "}\n"
    "if (\$process.ExitCode -isnot [int]) { exit 1 }\n"
    "exit \$process.ExitCode\n";
