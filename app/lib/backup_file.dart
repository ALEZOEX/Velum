import 'dart:io';
import 'dart:math';

import 'imports.dart';

/// [write] writes one validated export (at most 4 MiB) and leaves the handle open.
Future<void> writeBackupFile(
  File destination,
  Future<void> Function(RandomAccessFile) write, {
  bool preserveFileIdentity = false,
}) async {
  final type = await FileSystemEntity.type(
    destination.path,
    followLinks: false,
  );
  if (type != FileSystemEntityType.file &&
      type != FileSystemEntityType.notFound) {
    throw const FileSystemException(
      'Выберите обычный файл для резервной копии.',
    );
  }

  // A sibling file can inherit a more permissive DACL on Windows.
  if (type == FileSystemEntityType.file &&
      (Platform.isWindows || preserveFileIdentity)) {
    return _overwriteInPlace(destination, write);
  }

  final posix = Platform.isLinux || Platform.isMacOS;
  final staging = await destination.parent.createTemp('.velum-');
  final file = File('${staging.path}${Platform.pathSeparator}backup');
  var staged = false;
  try {
    await file.create(exclusive: true);
    staged = true;
    if (posix) {
      final chmod = await Process.run('chmod', ['600', '--', file.path]);
      if (chmod.exitCode != 0 || (await file.stat()).mode & 0x1ff != 0x180) {
        throw const FileSystemException('Не удалось защитить резервную копию.');
      }
    }
    final stream = await file.open(mode: FileMode.write);
    try {
      await write(stream);
      await stream.flush();
    } finally {
      await stream.close();
    }
    if (await FileSystemEntity.type(destination.path, followLinks: false) !=
        type) {
      throw const FileSystemException('Файл резервной копии изменился.');
    }
    // POSIX rename can replace a read-only file in a writable directory.
    if (posix &&
        type == FileSystemEntityType.file &&
        (await destination.stat()).mode & 0x80 == 0) {
      throw const FileSystemException(
        'Резервная копия доступна только для чтения.',
      );
    }
    await file.rename(destination.path);
    staged = false;
  } finally {
    if (staged) await _cleanUp(file);
    await _cleanUp(staging);
  }
}

Future<void> _cleanUp(FileSystemEntity entry) async {
  try {
    await entry.delete();
  } on FileSystemException {
    // Preserve the write error or the result of a successful rename.
  }
}

/// Keep the original file and its ACL. Roll back ordinary write failures on
/// the same locked handle. A crash or a failed rollback can still damage it.
Future<void> _overwriteInPlace(
  File destination,
  Future<void> Function(RandomAccessFile) write,
) async {
  final stream = await destination.open(mode: FileMode.append);
  try {
    await stream.lock();
    if (await FileSystemEntity.type(destination.path, followLinks: false) !=
        FileSystemEntityType.file) {
      throw const FileSystemException('Файл резервной копии изменился.');
    }
    final length = await stream.length();
    final count = min(length, 4 * maxImportBytes);
    await stream.setPosition(0);
    final original = await stream.read(count);
    try {
      if (original.length != count) {
        throw const FileSystemException('Не удалось прочитать прежнюю копию.');
      }
      await stream.setPosition(0);
      try {
        await write(stream);
        await stream.flush();
        // Keep any tail beyond the export limit intact until this last step.
        final written = await stream.position();
        if (written < length) await stream.truncate(written);
      } catch (_) {
        await stream.setPosition(0);
        await stream.writeFrom(original);
        await stream.truncate(length);
        await stream.flush();
        rethrow;
      }
    } finally {
      original.fillRange(0, original.length, 0);
    }
  } finally {
    await stream.close();
  }
}
