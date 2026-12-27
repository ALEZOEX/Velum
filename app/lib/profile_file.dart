import 'dart:typed_data';

import 'package:file_selector/file_selector.dart';
import 'package:flutter/services.dart';

import 'imports.dart';
import 'wireguard.dart';

const _large = FormatException('Файл слишком большой.');
const _invalid = FormatException(
  'Не удалось прочитать файл. Выберите локальный файл в UTF-8. '
  'Для JSON Xray доступно до 8 МиБ, для остальных файлов — до 1 МиБ.',
);

/// Never ask file_selector to copy a private document into the Android cache.
/// The platform picker validates the descriptor before reading any bytes.
Future<String?> pickProfileFile({required bool android}) async {
  Uint8List? bytes;
  try {
    if (android) {
      bytes = await const MethodChannel('app.velum/vpn')
          .invokeMethod<Uint8List>('pickProfiles');
    } else {
      final file = await openFile(
        acceptedTypeGroups: const [
          XTypeGroup(
            label: 'Конфигурация',
            extensions: ['txt', 'sub', 'conf', 'json'],
          ),
        ],
      );
      if (file == null) return null;
      final size = await file.length();
      if (size > maxFullXrayBytes) throw _large;
      if (size < 1) throw _invalid;
      final chunks = BytesBuilder(copy: false);
      await for (final chunk in file.openRead(0, size)) {
        if (chunks.length + chunk.length > size) throw _invalid;
        chunks.add(chunk);
      }
      if (chunks.length != size || await file.length() != size) throw _invalid;
      bytes = chunks.takeBytes();
    }
  } catch (error) {
    // Platform and filesystem errors may contain private paths or URI values.
    if (identical(error, _large)) rethrow;
    throw _invalid;
  }
  if (bytes == null) return null;
  if (bytes.isEmpty) throw _invalid;
  if (bytes.length > maxFullXrayBytes) throw _large;
  final text = decodeProfileFile(bytes);
  if (bytes.length > maxImportBytes && !isLocalJson(text)) throw _large;
  return text;
}

bool isLocalJson(String text) {
  final start = text.trimLeft();
  return start.startsWith('{') || start.startsWith('[');
}
