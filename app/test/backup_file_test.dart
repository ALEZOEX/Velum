import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:velum/backup_file.dart';

void main() {
  late Directory directory;
  late File backup;

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('velum-export-');
    addTearDown(() => directory.delete(recursive: true));
    backup = File('${directory.path}/копия.json');
  });

  test('create and replace publish only complete private files', () async {
    await writeBackupFile(backup, (stream) async {
      await stream.writeString('previous');
      expect(await backup.exists(), isFalse);
    });
    await writeBackupFile(backup, (stream) async {
      if (Platform.isLinux || Platform.isMacOS) {
        expect((await File(stream.path).stat()).mode & 0x1ff, 0x180);
      }
      await stream.writeString('копия');
      if (!Platform.isWindows) expect(await backup.readAsString(), 'previous');
    });

    expect(await backup.readAsString(), 'копия');
    if (Platform.isLinux || Platform.isMacOS) {
      expect((await backup.stat()).mode & 0x1ff, 0x180);
    }
    expect(await directory.list().length, 1);
  });

  test('flush failure preserves the previous file and cleans up', () async {
    await backup.writeAsString('previous');
    await expectLater(
      writeBackupFile(backup, (stream) async {
        await stream.writeString('new');
        await stream.close();
      }),
      throwsA(isA<FileSystemException>()),
    );
    expect(await backup.readAsString(), 'previous');
    expect(await directory.list().length, 1);
  }, skip: Platform.isWindows);

  test('a missing staged file cannot replace the original', () async {
    await backup.writeAsString('previous');
    await expectLater(
      writeBackupFile(backup, (stream) async {
        await stream.writeString('new');
        await File(stream.path).delete();
      }),
      throwsA(isA<FileSystemException>()),
    );
    expect(await backup.readAsString(), 'previous');
    expect(await directory.list().length, 1);
  }, skip: Platform.isWindows);

  test('a Windows lock conflict cannot truncate a backup', () async {
    await backup.writeAsString('previous');
    final locked = await backup.open(mode: FileMode.append);
    try {
      await locked.lock();
      await expectLater(
        writeBackupFile(backup, (stream) => stream.writeString('new')),
        throwsA(isA<FileSystemException>()),
      );
    } finally {
      await locked.close();
    }
    expect(await backup.readAsString(), 'previous');
    expect(await directory.list().length, 1);
  }, skip: !Platform.isWindows);

  test('a partial write cannot corrupt an existing backup', () async {
    await backup.writeAsString('previous');
    const failure = FileSystemException('synthetic write failure');
    await expectLater(
      writeBackupFile(backup, (stream) async {
        await stream.writeString('partial');
        throw failure;
      }),
      throwsA(same(failure)),
    );
    expect(await backup.readAsString(), 'previous');
    expect(await directory.list().length, 1);
  });

  test(
    'in-place overwrite preserves bytes and length on write failure',
    () async {
      for (final length in [0, 3, 4 * 1024 * 1024 + 3]) {
        final original = Uint8List(length)..fillRange(0, length, 0x7f);
        await backup.writeAsBytes(original);
        const failure = FileSystemException('synthetic write failure');
        await expectLater(
          writeBackupFile(backup, (stream) async {
            await stream.writeString('partial');
            throw failure;
          }, preserveFileIdentity: true),
          throwsA(same(failure)),
        );
        expect(await backup.readAsBytes(), orderedEquals(original));
        expect(await directory.list().length, 1);
      }
    },
  );

  test('in-place overwrite truncates only after a successful write', () async {
    await backup.writeAsString('previous');
    await writeBackupFile(
      backup,
      (stream) => stream.writeString('new'),
      preserveFileIdentity: true,
    );
    expect(await backup.readAsString(), 'new');
    expect(await directory.list().length, 1);
  });

  test('a failed first export leaves no partial backup', () async {
    await expectLater(
      writeBackupFile(backup, (stream) async {
        await stream.writeString('partial');
        throw const FileSystemException('synthetic write failure');
      }),
      throwsA(isA<FileSystemException>()),
    );
    expect(await directory.list().isEmpty, isTrue);
  });

  test('a file created while exporting is left in place', () async {
    await expectLater(
      writeBackupFile(backup, (stream) async {
        await stream.writeString('new');
        await backup.writeAsString('other export');
      }),
      throwsA(isA<FileSystemException>()),
    );
    expect(await backup.readAsString(), 'other export');
    expect(await directory.list().length, 1);
  });

  test('replacement respects read-only backups', () async {
    await backup.writeAsString('previous');
    final result = await Process.run('chmod', ['400', backup.path]);
    expect(result.exitCode, 0);
    await expectLater(
      writeBackupFile(backup, (stream) => stream.writeString('new')),
      throwsA(isA<FileSystemException>()),
    );
    expect(await backup.readAsString(), 'previous');
    expect((await backup.stat()).mode & 0x1ff, 0x100);
    expect(await directory.list().length, 1);
  }, skip: Platform.isWindows);

  test('exports never follow an existing link', () async {
    final other = File('${directory.path}/other');
    await other.writeAsString('original');
    final link = await Link(backup.path).create(other.path);
    await expectLater(
      writeBackupFile(backup, (stream) => stream.writeString('new')),
      throwsA(isA<FileSystemException>()),
    );
    expect(await other.readAsString(), 'original');
    expect(await link.target(), other.path);
    expect(await directory.list().length, 2);
  }, skip: Platform.isWindows);
}
