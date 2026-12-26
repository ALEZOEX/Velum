import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'route_dataset.dart';
import 'route_profiles.dart';

/// Feed URLs can contain credentials. Only the local settings document holds
/// them. Neither a route export nor a connection request includes this map.
Uri routeFeedUrl(Object? raw) {
  const invalid = FormatException(
    'Введите HTTPS-ссылку на профиль без логина, пароля и фрагмента.',
  );
  if (raw is! String ||
      raw.length > 4096 ||
      raw.contains(RegExp(r'[\s\\\x00-\x1f]'))) {
    throw invalid;
  }
  final uri = Uri.tryParse(raw);
  if (uri == null ||
      uri.toString().length > 4096 ||
      uri.scheme != 'https' ||
      uri.host.isEmpty ||
      uri.hasFragment ||
      uri.authority.contains('@') ||
      uri.port < 1 ||
      uri.port > 65535) {
    throw invalid;
  }
  return uri;
}

Map<String, String> validateRouteFeeds(Object? raw, RoutingProfiles profiles) {
  if (raw is! Map || raw.length > 50) {
    throw const FormatException('Проверьте подписки маршрутизации.');
  }
  final names = {profiles.active.name, for (final p in profiles.others) p.name};
  final out = <String, String>{};
  for (final entry in raw.entries) {
    if (!names.contains(entry.key)) {
      throw const FormatException('Нет профиля для подписки маршрутизации.');
    }
    out[entry.key as String] = routeFeedUrl(entry.value).toString();
  }
  return out;
}

/// Inactive profiles may reference a file that has since gone missing.
/// Only new or changed feeds need a strict check before replacing the
/// previous copy. Removing an unrelated subscription must work offline.
({Map<String, dynamic> patch, List<RouteProfile> changedGeo})
prepareRouteFeedPatch(
  Map<String, dynamic> current,
  Map<String, dynamic> patch, {
  required bool android,
}) {
  final next = RoutingProfiles.read(
    {...current, ...patch},
    android: android,
    retainLegacy: true,
  );
  final feeds = validateRouteFeeds(patch['routeFeeds'], next);
  final existing = current['routeFeeds'] as Map;
  final previous = {
    for (final p in (current['routeProfiles'] as List).cast<Map>())
      p['name']: p['rules'],
  };
  final changed = <RouteProfile>[];
  for (final profile in next.others) {
    final name = profile.name;
    if (!feeds.containsKey(name) || !usesDatasets(profile.rules)) continue;
    if (feeds[name] != existing[name] ||
        jsonEncode(previous[name]) != jsonEncode(profile.rules)) {
      changed.add(profile);
    }
  }
  // Use the parsed snapshot after the catalog request, even if the caller
  // mutates the argument while waiting.
  return (
    changedGeo: changed,
    patch: {
      ...patch,
      'routeFeeds': feeds,
      if (patch.containsKey('routeProfiles'))
        'routeProfiles': [for (final p in next.others) p.toJson()],
    },
  );
}

const _maxBytes = 1024 * 1024;
const _incomplete = FormatException(
  'Сервер вернул неполный профиль маршрутизации.',
);
const _tooLarge = FormatException('Профиль больше 1 МиБ.');
// VelumClient owns the connection timeout and the overall 15-second deadline.
const _idleTimeout = Duration(seconds: 10);

// Even FormatException from the HTTP stack can include the private feed URL.
// Keep local validation messages outside this boundary.
Future<T> _transport<T>(Future<T> Function() operation) async {
  try {
    return await operation();
  } on TimeoutException {
    throw const FormatException('Истекло время ожидания ответа сервера.');
  } catch (_) {
    throw const FormatException(
      'Не удалось получить профиль. Проверьте соединение и HTTPS-ссылку.',
    );
  }
}

Future<String> readRoutingResponse(
  int code,
  Stream<List<int>> stream, {
  int contentLength = -1,
  bool hasRange = false,
  bool decompressed = false,
}) async {
  if (code != HttpStatus.ok || hasRange || contentLength > _maxBytes) {
    // Don't drain an untrusted, potentially unbounded error response.
    await _transport(() => stream.listen(null).cancel());
    if (code == HttpStatus.notModified) {
      throw const FormatException(
        'Сервер вернул HTTP 304 без профиля. Ожидается полный профиль.',
      );
    }
    if (code != HttpStatus.ok) {
      throw FormatException(
        code >= 300 && code < 400
            ? 'Сервер вернул HTTP $code. Перенаправления отключены.'
            : 'Сервер вернул HTTP $code.',
      );
    }
    if (hasRange) throw _incomplete;
    throw _tooLarge;
  }

  // Content-Length can be missing or describe compressed bytes. Bound the
  // decoded stream too, copying chunks so small views don't pin large buffers.
  final bytes = BytesBuilder();
  final complete = await _transport(() async {
    await for (final chunk in stream.timeout(_idleTimeout)) {
      if (chunk.length > _maxBytes - bytes.length) return false;
      bytes.add(chunk);
    }
    return true;
  });
  if (!complete) throw _tooLarge;
  if (!decompressed && contentLength >= 0 && bytes.length != contentLength) {
    throw _incomplete;
  }
  try {
    return utf8.decode(bytes.takeBytes());
  } on FormatException {
    throw const FormatException('Ожидается профиль маршрутизации в UTF-8.');
  }
}

Future<String> fetchRoutingSource(HttpClient http, Uri url) async {
  final source = routeFeedUrl(url.toString());
  final (response, status, length, hasRange, decompressed) = await _transport(
    () async {
      final request = await http.getUrl(source);
      request.followRedirects = false;
      try {
        final response = await request.close().timeout(_idleTimeout);
        return (
          response,
          response.statusCode,
          response.contentLength,
          response.headers[HttpHeaders.contentRangeHeader] != null,
          response.compressionState ==
              HttpClientResponseCompressionState.decompressed,
        );
      } on TimeoutException {
        request.abort();
        rethrow;
      }
    },
  );
  return readRoutingResponse(
    status,
    response,
    contentLength: length,
    hasRange: hasRange,
    decompressed: decompressed,
  );
}
