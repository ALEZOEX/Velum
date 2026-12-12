import 'dart:io';
import 'dart:typed_data';

import 'package:file_selector/file_selector.dart';

import 'route_rules.dart';

Future<String?> selectProcessFile({required bool windows}) async {
  final file = await openFile(
    acceptedTypeGroups: [
      if (windows)
        const XTypeGroup(label: 'Исполняемые файлы', extensions: ['exe']),
    ],
  );
  return file?.path;
}

// The same text must reach the engine, including case. Never trim a file
// name into a rule for a different file.
String _checkedRule(String value) {
  final rule = validateRouteRule({
    'type': 'process',
    'value': value,
    'action': 'proxy',
  }, android: false);
  if (rule['value'] != value) {
    throw const FormatException('Проверьте пробелы в имени файла.');
  }
  return value;
}

const _windowsError = FormatException(
  'Укажите имя приложения с расширением .exe без пути и аргументов.',
);
final _reserved = RegExp(
  r'^(?:con|prn|aux|nul|com[1-9¹²³]|lpt[1-9¹²³])(?:\.|$)',
  caseSensitive: false,
);
bool _windowsPart(String part) =>
    part.isNotEmpty &&
    !part.endsWith('.') &&
    !part.endsWith(' ') &&
    !_reserved.hasMatch(part) &&
    !RegExp(r'[\\/:*?"<>|\x00-\x1f\x7f\u202a-\u202e\u2066-\u2069]')
        .hasMatch(part);

String validateWindowsProcessName(String name) {
  if (!_windowsPart(name) ||
      name.length <= 4 ||
      name.length > 255 ||
      !name.toLowerCase().endsWith('.exe')) {
    throw _windowsError;
  }
  return _checkedRule(name);
}

// A file dialog returns an absolute path. Never accept device paths, shares,
// drive-relative paths or alternate data streams.
String windowsProcessName(String path) {
  if (!RegExp(r'^[A-Za-z]:[\\/]').hasMatch(path)) throw _windowsError;
  final parts = path.substring(3).split(RegExp(r'[\\/]'));
  if (!parts.every(_windowsPart)) throw _windowsError;
  return validateWindowsProcessName(parts.last);
}

const _linuxError = FormatException(
  'Выберите доступный исполняемый файл ELF по абсолютному пути.',
);

bool _linuxPath(String path) =>
    path.startsWith('/') &&
    !path.startsWith('//') &&
    !path.contains('\x00') &&
    !RegExp(r'^/(dev|sys|proc)(/|$)').hasMatch(path);

Future<String> linuxProcessPath(String path) async {
  if (!Platform.isLinux || !_linuxPath(path)) throw _linuxError;
  try {
    final resolved = await File(path).resolveSymbolicLinks();
    if (!_linuxPath(resolved)) throw _linuxError;
    _checkedRule(resolved);
    final file = File(resolved);
    final stat = await file.stat();
    // Require a regular file and at least one execute bit (0111).
    if (stat.type != FileSystemEntityType.file || stat.mode & 0x49 == 0) {
      throw _linuxError;
    }
    final handle = await file.open();
    try {
      // Only inspect the fixed-size ELF header. ET_DYN includes PIE.
      final bytes = await handle.read(64);
      if (bytes.length < 52 ||
          bytes[0] != 0x7f ||
          bytes[1] != 69 ||
          bytes[2] != 76 ||
          bytes[3] != 70 ||
          (bytes[4] != 1 && bytes[4] != 2) ||
          (bytes[5] != 1 && bytes[5] != 2) ||
          bytes[6] != 1) {
        throw _linuxError;
      }
      final header = ByteData.sublistView(bytes);
      final order = bytes[5] == 1 ? Endian.little : Endian.big;
      final is64 = bytes[4] == 2;
      final size = is64 ? 64 : 52;
      final type = header.getUint16(16, order);
      final entry = is64
          ? header.getUint64(24, order)
          : header.getUint32(24, order);
      if (bytes.length < size ||
          stat.size <= size ||
          (type != 2 && type != 3) ||
          header.getUint32(20, order) != 1 ||
          header.getUint16(is64 ? 52 : 40, order) != size ||
          entry == 0) {
        throw _linuxError;
      }
    } finally {
      await handle.close();
    }
    return resolved;
  } on FileSystemException {
    throw _linuxError;
  }
}
