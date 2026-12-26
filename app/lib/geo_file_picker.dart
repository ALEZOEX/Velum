import 'dart:convert';
import 'dart:io';

import 'package:file_selector/file_selector.dart';
import 'package:flutter/services.dart';

const _profileLimit = 1024 * 1024;
const _invalidFile = FormatException(
  'Не удалось прочитать файл. Выберите локальный файл .json до 2 МиБ.',
);

Future<Uint8List?> pickGeoFile({required bool android}) =>
    _pickLocalJson(android, 2 * 1024 * 1024);

Future<String?> pickRoutingProfileFile({required bool android}) async {
  try {
    final bytes = await _pickLocalJson(android, _profileLimit);
    if (bytes == null) return null;
    final text = utf8.decode(bytes);
    if (text.trimLeft().startsWith('{')) return text;
  } on FormatException {
    // Don't expose the decoder's input or the underlying picker error.
  }
  throw const FormatException(
    'Выберите локальный файл профиля .json в UTF-8 до 1 МиБ.',
  );
}

Future<Uint8List?> _pickLocalJson(bool android, int maxBytes) async {
  try {
    if (android) {
      final bytes = await const MethodChannel('app.velum/vpn')
          .invokeMethod<Uint8List>('pickGeo');
      if (bytes == null) return null;
      if (bytes.isEmpty || bytes.length > maxBytes) throw _invalidFile;
      return bytes;
    }

    final selection = await openFile(
      acceptedTypeGroups: const [
        XTypeGroup(label: 'JSON', extensions: ['json']),
      ],
    );
    if (selection == null) return null;
    return await _readLocalFile(selection.path, maxBytes);
  } catch (_) {
    // Platform and filesystem errors may contain private paths or provider data.
    throw _invalidFile;
  }
}

Future<Uint8List> _readLocalFile(String path, int maxBytes) async {
  final file = File(path);
  if (!file.isAbsolute ||
      !path.toLowerCase().endsWith('.json') ||
      path.startsWith('//') ||
      (Platform.isWindows &&
          !RegExp(r'^[A-Za-z]:[\\/][^:]+$').hasMatch(path))) {
    throw _invalidFile;
  }
  for (var dir = file.parent; dir.path != dir.parent.path; dir = dir.parent) {
    if (await FileSystemEntity.type(dir.path, followLinks: false) !=
        FileSystemEntityType.directory) {
      throw _invalidFile;
    }
  }

  if (await FileSystemEntity.type(path, followLinks: false) !=
      FileSystemEntityType.file) {
    throw _invalidFile;
  }
  final stat = await file.stat();
  if (stat.type != FileSystemEntityType.file ||
      (!Platform.isWindows && (stat.mode & 0xf000) != 0x8000) ||
      stat.size <= 0 ||
      stat.size > maxBytes) {
    throw _invalidFile;
  }

  final handle = await file.open();
  try {
    if (await handle.length() != stat.size ||
        await FileSystemEntity.type(path, followLinks: false) !=
            FileSystemEntityType.file) {
      throw _invalidFile;
    }
    // Never read past the original size, even if the file grows during I/O.
    final bytes = await handle.read(stat.size);
    if (bytes.length != stat.size || await handle.length() != stat.size) {
      throw _invalidFile;
    }
    return bytes;
  } finally {
    await handle.close();
  }
}
