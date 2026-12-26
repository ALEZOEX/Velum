import 'dart:convert';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';

import 'route_dataset.dart';

const _unknown = FormatException(
  'Файл не совпадает ни с одним набором текущего каталога. '
  'Проверьте версию и целостность файла.',
);
const _invalidPack = FormatException(
  'Некорректный пакет геобаз. Выберите пакет Velum без повторяющихся наборов.',
);

typedef _File = ({RouteDataset entry, Uint8List bytes});

/// Identifies one installable raw file, excluding packs and current installs.
Future<RouteDataset> matchGeoFile(
  List<RouteDataset> catalog,
  Uint8List bytes,
) async {
  final file = (await _match(catalog, bytes, allowPack: false)).single;
  if (!file.entry.canInstall) {
    throw FormatException('${file.entry.title} — набор уже установлен.');
  }
  return file.entry;
}

/// Matches a raw file or a complete pack, including current installs.
/// Pass the complete authenticated catalog. Recheck it after awaiting and
/// use importGeoFile for each installation to verify the bytes again.
Future<List<({RouteDataset entry, Uint8List bytes})>> matchGeoFiles(
  List<RouteDataset> catalog,
  Uint8List bytes,
) => _match(catalog, bytes, allowPack: true);

Future<List<_File>> _match(
  List<RouteDataset> catalog,
  Uint8List bytes, {
  required bool allowPack,
}) async {
  if (catalog.isEmpty) {
    throw const FormatException('Обновите список геобаз и повторите попытку.');
  }
  if (bytes.isEmpty || bytes.length > 2 * 1024 * 1024) {
    throw const FormatException('Выберите непустой файл геобаз до 2 МиБ.');
  }
  final entries = List.of(catalog);
  final snapshot = Uint8List.fromList(bytes);
  try {
    final files = snapshot.length > 32768
        ? await Isolate.run(() => _verify(entries, snapshot, allowPack))
        : _verify(entries, snapshot, allowPack);
    // Objects returned by another isolate do not preserve catalog identity.
    return [
      for (final (index, data) in files) (entry: entries[index], bytes: data),
    ];
  } on FormatException {
    rethrow;
  } catch (_) {
    throw const FormatException('Не удалось проверить файл геобазы.');
  }
}

List<(int, Uint8List)> _verify(
  List<RouteDataset> entries,
  Uint8List bytes,
  bool allowPack,
) {
  final sizes = {for (final entry in entries) entry.size};
  final ids = <String>{};
  final hashes = <String>{};
  final results = <(int, Uint8List)>[];
  for (final data in _unpack(bytes, allowPack, entries.length)) {
    if (!sizes.contains(data.length)) throw _unknown;
    final digest = sha256.convert(data).toString();
    int? index;
    for (final (i, entry) in entries.indexed) {
      if (entry.size != data.length || entry.sha256.toLowerCase() != digest) {
        continue;
      }
      if (index != null) {
        throw const FormatException(
          'Файл подходит к нескольким наборам. Выберите набор в каталоге вручную.',
        );
      }
      index = i;
    }
    if (index == null) throw _unknown;
    final entry = entries[index];
    if (!ids.add(entry.id) || !hashes.add(digest)) throw _invalidPack;
    if (!entry.canInstall && !entry.installed) {
      throw FormatException('${entry.title} — ${entry.issue!.message}');
    }
    results.add((index, data));
  }
  return results;
}

Iterable<Uint8List> _unpack(Uint8List bytes, bool allowPack, int count) sync* {
  final first = bytes.indexWhere(
    (b) => b != 32 && b != 9 && b != 10 && b != 13,
  );
  if (!allowPack || first < 0 || bytes[first] != 0x5b) {
    yield bytes;
    return;
  }
  // Bound allocation before decoding: even a 2 MiB input can contain
  // a million nested arrays. Only the outer array may contain delimiters
  // outside quoted strings. The JSON decoder still checks all syntax.
  var quoted = false;
  var files = 0;
  for (var i = first + 1; i < bytes.length; i++) {
    final byte = bytes[i];
    if (quoted && byte == 0x5c) {
      i++; // Escaped character.
    } else if (byte == 0x22) {
      quoted = !quoted;
    } else if (!quoted) {
      if (byte == 0x5b || byte == 0x7b) throw _invalidPack;
      if (byte == 0x2c) files++;
      if (files > count || files > 64) throw _invalidPack;
    }
  }
  final Object? pack;
  try {
    pack = jsonDecode(utf8.decode(bytes));
  } on FormatException {
    // Do not surface parser errors containing untrusted file contents.
    throw _invalidPack;
  }
  if (pack is! List ||
      pack.length < 2 ||
      pack.first != 'velum-geo-v1' ||
      pack.any((e) => e is! String)) {
    throw _invalidPack;
  }
  for (final text in pack.skip(1).cast<String>()) {
    // UTF-8 encoding would silently replace unpaired surrogate escapes.
    if (text.runes.any((r) => r >= 0xd800 && r <= 0xdfff)) throw _invalidPack;
    yield utf8.encode(text);
  }
}
