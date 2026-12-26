import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:velum/desktop_qr.dart';
import 'package:velum/linux_qr_file.dart';

void main() {
  if (!Platform.isLinux) return;

  late Directory directory;
  late File file;
  final original = Uint8List.fromList(List.generate(64, (i) => i));

  setUp(() {
    directory = Directory.systemTemp.createTempSync('velum-qr-fd-');
    file = File('${directory.path}/мой код.png');
  });
  tearDown(() => directory.deleteSync(recursive: true));

  test('rejects a FIFO without waiting for a writer', () async {
    final result = await Process.run('mkfifo', [file.path]);
    expect(result.exitCode, 0);
    try {
      await expectLater(
        readDesktopQr(file.path).timeout(const Duration(seconds: 3)),
        throwsFormatException,
      );
    } finally {
      // Unblock a pending open even if the regression returns.
      await Process.run('sh', ['-c', r'exec 3<>"$1"', 'sh', file.path]);
    }
  });

  test('uses the opened file even if its name becomes a symlink', () {
    file.writeAsBytesSync(original);
    final replacement = File('${directory.path}/replacement.png')
      ..writeAsBytesSync(Uint8List(96));
    final bytes = readLinuxQrFile(
      file.path,
      afterOpen: () {
        file.deleteSync();
        Link(file.path).createSync(replacement.path);
      },
    );
    expect(bytes, original);
    expect(() => readLinuxQrFile(file.path), throwsFormatException);
  });

  test('allows directory aliases and rejects embedded NUL', () {
    file.writeAsBytesSync(original);
    final alias = Link('${directory.path}/alias')..createSync(directory.path);
    expect(readLinuxQrFile('${alias.path}/мой код.png'), original);
    expect(
      () => readLinuxQrFile('${file.path}\x00.png'),
      throwsFormatException,
    );
  });
}
