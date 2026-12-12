// Capture the unelevated caller before RunAs. The elevated daemon compares
// this SID with its own token and never grants access based on the argument.
String windowsServiceInstallScript(String executable) =>
    "\$ErrorActionPreference = 'Stop'\n"
    "\$sid = [System.Security.Principal.WindowsIdentity]::GetCurrent().User.Value\n"
    "if (\$sid -cnotmatch '^S-1-[0-9]+(-[0-9]+)+\$') { exit 1 }\n"
    "\$arguments = '--service gui-install:' + \$sid + ' --tun'\n"
    "\$process = Start-Process -FilePath '${executable.replaceAll("'", "''")}' "
    "-ArgumentList \$arguments -Verb RunAs -PassThru -Wait -WindowStyle Hidden\n"
    "exit \$process.ExitCode\n";
