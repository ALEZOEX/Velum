import 'dart:convert';

// Capture the unelevated caller before RunAs. The elevated daemon compares
// this SID with its own token and never grants access based on the argument.
String windowsServiceInstallScript(String executable) =>
    "\$ErrorActionPreference = 'Stop'\n"
    "\$sid = [System.Security.Principal.WindowsIdentity]::GetCurrent().User.Value\n"
    "if (\$sid -cnotmatch '^S-1-[0-9]+(-[0-9]+)+\$') { exit 1 }\n"
    "\$arguments = '--service gui-install:' + \$sid + ' --tun'\n"
    "\$exe = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String('"
    "${base64Encode(utf8.encode(executable))}'))\n"
    "\$process = Start-Process -FilePath \$exe "
    "-ArgumentList \$arguments -Verb RunAs -PassThru -Wait -WindowStyle Hidden\n"
    "if (\$process.ExitCode -isnot [int]) { exit 1 }\n"
    "exit \$process.ExitCode\n";
