import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:velum/windows_service_install.dart';

void main() {
  test('RunAs binds GUI installation to the initial SID before elevation', () {
    const path = r"C:\O’Connor\Тест Alice's $tmp\velumd.exe";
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
    expect(script, endsWith('exit \$process.ExitCode\n'));
    expect(script, isNot(contains('--service install')));
    expect(script, isNot(contains('--service-account')));
  });
}
