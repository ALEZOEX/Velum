import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:velum/windows_service_install.dart';

void main() {
  const path = r"C:\O’Connor\Тест Alice's $tmp\velumd.exe";

  test('Only the private installer codes diagnose UAC outcomes', () {
    final mismatch = windowsServiceInstallError(0x20564C01).message;
    expect(mismatch, contains('другая учётная запись'));
    expect(mismatch, contains('текущего пользователя Windows'));
    expect(mismatch, contains('Локальный прокси'));
    expect(mismatch, isNot(contains('администратор')));
    expect(mismatch, isNot(contains('S-1-')));
    expect(
      windowsServiceInstallError(0x20564C02).message,
      contains('Запрос UAC отменён'),
    );
    for (final code in [1, 5, 37, 1223, -1]) {
      final message = windowsServiceInstallError(code).message;
      expect(message, contains('(код $code)'));
      expect(message, isNot(contains('другая учётная запись')));
      expect(message, isNot(contains('Запрос UAC отменён')));
    }
  });

  test('RunAs binds GUI installation to the initial SID before elevation', () {
    final script = windowsServiceInstallScript(path);
    final read = script.indexOf(
      '[System.Security.Principal.WindowsIdentity]::GetCurrent().User.Value',
    );
    final gate = script.indexOf(r'if ($sid -cnotmatch');
    final request = script.indexOf(
      r"'--service gui-install:' + $sid + ' --tun'",
    );
    final elevate = script.indexOf('-Verb RunAs');
    expect(read, greaterThan(0));
    expect(gate, greaterThan(read));
    expect(request, greaterThan(gate));
    expect(elevate, greaterThan(request));
    expect(script, contains(r'-FilePath $exe '));
    expect(script, isNot(contains('Connor')));
    final data = RegExp(r"FromBase64String\('([A-Za-z0-9+/=]+)'\)")
        .firstMatch(script)!
        .group(1)!;
    expect(utf8.decode(base64Decode(data)), path);
    expect(script, contains(r'if ($process.ExitCode -isnot [int]) { exit 1 }'));
    expect(script, endsWith('exit \$process.ExitCode\n'));
    expect(script, isNot(contains('--service install')));
    expect(script, isNot(contains('--service-account')));
  });

  test(
    'Windows PowerShell binds the caller SID and propagates installer outcomes',
    () async {
      // Only the launch is simulated. Never request elevation or run a daemon.
      const stub = r'''
function Start-Process {
  param($FilePath, $ArgumentList, $Verb, [switch]$PassThru, [switch]$Wait, $WindowStyle)
  $caller = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
  if ($FilePath -cne $env:VELUM_TEST_PATH -or
      $ArgumentList -cne "--service gui-install:$caller --tun" -or
      $Verb -ne 'RunAs' -or !$PassThru -or !$Wait -or $WindowStyle -ne 'Hidden') {
    exit 90
  }
  [Console]::WriteLine('launch')
  switch ($env:VELUM_TEST_OUTCOME) {
    'cancel' { throw [ComponentModel.Win32Exception]::new(1223) }
    'denied' { throw [ComponentModel.Win32Exception]::new(5) }
    'untyped' { throw 'Simulated cancellation 1223' }
    'unknown' { return [pscustomobject]@{ ExitCode = $null } }
    default { return [pscustomobject]@{ ExitCode = [int]$env:VELUM_TEST_OUTCOME } }
  }
}
''';
      final script = stub + windowsServiceInstallScript(path);
      final encoded = base64Encode([
        for (final unit in script.codeUnits) ...[unit & 255, unit >> 8],
      ]);
      for (final (outcome, code) in [
        ('0', 0),
        ('37', 37),
        ('1223', 1223),
        ('${0x20564C01}', 0x20564C01),
        ('cancel', 0x20564C02),
        ('denied', 1),
        ('untyped', 1),
        ('unknown', 1),
      ]) {
        final result = await Process.run(
          'powershell.exe',
          ['-NoProfile', '-NonInteractive', '-EncodedCommand', encoded],
          environment: {'VELUM_TEST_PATH': path, 'VELUM_TEST_OUTCOME': outcome},
        );
        expect(result.stdout.trim(), 'launch', reason: outcome);
        expect(result.exitCode, code, reason: outcome);
      }
    },
    skip: !Platform.isWindows,
  );
}
