import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:velum/linux_install_hint.dart';

void main() {
  test('Linux bundle paths are quoted and incomplete builds use relative steps', () {
    const steps =
        'python3 ./scripts/init-client.py && sudo ./scripts/install-linux-service.sh';
    final root = Directory.systemTemp.createTempSync('velum hint ');
    try {
      final bundle = Directory("${root.path}/John's \$(false); !")
        ..createSync();
      final executable = '${bundle.path}/velum';
      final scripts = Directory('${bundle.path}/scripts')..createSync();
      File('${scripts.path}/install-linux-service.sh').createSync();
      expect(linuxInstallCommand(executable), steps);
      File('${scripts.path}/init-client.py').createSync();
      expect(
        linuxInstallCommand(executable),
        "(cd -P -- '${root.path}/John'\\''s \$(false); !' && $steps)",
      );
      expect(linuxInstallCommand('${bundle.path}/build/linux/velum'), steps);
      expect(linuxInstallCommand('${bundle.path}/flutter_tester'), steps);
      final moved = bundle.renameSync('${bundle.path}\nnext');
      expect(linuxInstallCommand('${moved.path}/velum'), steps);
    } finally {
      root.deleteSync(recursive: true);
    }
  }, skip: !Platform.isLinux);
}
