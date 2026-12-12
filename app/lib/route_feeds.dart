import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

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

const _maxBytes = 1024 * 1024;

Future<String> readRoutingResponse(int code, Stream<List<int>> stream) async {
  if (code != HttpStatus.ok) {
    throw const FormatException(
      'Сервер отклонил запрос. Перенаправления отключены.',
    );
  }
  final bytes = BytesBuilder(copy: false);
  await for (final chunk in stream) {
    if (chunk.length > _maxBytes - bytes.length) {
      throw const FormatException('Профиль больше 1 МБ.');
    }
    bytes.add(chunk);
  }
  try {
    return utf8.decode(bytes.takeBytes());
  } on FormatException {
    throw const FormatException('Ожидается профиль маршрутизации в UTF-8.');
  }
}

Future<String> fetchRoutingSource(HttpClient http, Uri url) async {
  try {
    final request = await http.getUrl(routeFeedUrl(url.toString()));
    request.followRedirects = false;
    final response = await request.close();
    return await readRoutingResponse(response.statusCode, response);
  } catch (_) {
    throw const FormatException(
      'Не удалось получить профиль. Проверьте HTTPS-ссылку и размер ответа до 1 МБ. Перенаправления отключены.',
    );
  }
}
