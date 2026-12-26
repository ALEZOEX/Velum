import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'imports.dart';

const _idleTimeout = Duration(seconds: 10);
const _tooLarge = _InvalidResponse('Подписка больше 1 МБ.');
const _incomplete = _InvalidResponse('Сервер вернул неполный ответ подписки.');

// Only our own diagnostics may be shown or saved. Even a FormatException
// from the transport can contain a private subscription URL or body.
class _InvalidResponse extends FormatException {
  const _InvalidResponse(super.message);
}

Future<Uint8List> _readBody(StreamIterator<List<int>> chunks) async {
  final bytes = BytesBuilder();
  while (await chunks.moveNext()) {
    final chunk = chunks.current;
    if (chunk.length > maxImportBytes - bytes.length) throw _tooLarge;
    bytes.add(chunk);
  }
  return bytes.takeBytes();
}

/// The caller owns [client] and closes it on completion or shutdown.
Future<({String body, Map<String, String> headers})> fetchSubscriptionResponse(
  HttpClient client,
  Uri source,
  String userAgent,
) async {
  if (source.scheme != 'https' ||
      source.host.isEmpty ||
      source.userInfo.isNotEmpty) {
    throw const FormatException(
      'Для подписки нужен HTTPS URL без встроенного пароля.',
    );
  }
  try {
    final request = await client.getUrl(source).timeout(_idleTimeout);
    request.followRedirects = false;
    request.headers.set(HttpHeaders.userAgentHeader, userAgent);
    final HttpClientResponse response;
    try {
      response = await request.close().timeout(_idleTimeout);
    } on TimeoutException {
      request.abort();
      rethrow;
    }
    final status = response.statusCode;
    if (status != HttpStatus.ok) {
      await response.listen(null).cancel();
      throw _InvalidResponse(
        status >= 300 && status < 400
            ? 'Подписка вернула HTTP $status. Перенаправления отключены.'
            : 'Подписка вернула HTTP $status.',
      );
    }
    final header = response.headers.value;
    // We never request ranges. Even a 200 response can describe a fragment
    // whose Content-Length matches a syntactically valid subset of the feed.
    if (header(HttpHeaders.contentRangeHeader) != null) {
      await response.listen(null).cancel();
      throw _incomplete;
    }
    final declared = header(HttpHeaders.contentLengthHeader);
    final length = declared == null ? null : int.parse(declared);
    if (length != null && length > maxImportBytes) {
      await response.listen(null).cancel();
      throw _tooLarge;
    }

    // Content-Length may be missing or describe the compressed payload.
    // Also bound the decoded bytes and the time for a slow but active stream.
    final chunks = StreamIterator(response.timeout(_idleTimeout));
    final Uint8List bytes;
    try {
      bytes = await _readBody(chunks).timeout(const Duration(seconds: 30));
    } finally {
      await chunks.cancel();
    }
    if (length != null &&
        header(HttpHeaders.contentEncodingHeader) != 'gzip' &&
        bytes.length != length) {
      throw _incomplete;
    }
    final String body;
    try {
      body = utf8.decode(bytes);
    } on FormatException {
      throw const _InvalidResponse('Ожидается подписка в UTF-8.');
    }
    if (body.trim().isEmpty) {
      throw const _InvalidResponse('Сервер вернул пустой ответ подписки.');
    }
    final headers = <String, String>{};
    for (final name in const [
      'subscription-userinfo',
      'profile-title',
      'support-url',
      'profile-web-page-url',
      'announce',
    ]) {
      try {
        final value = header(name);
        if (value != null) headers[name] = value;
      } on HttpException {
        // HttpHeaders.value throws for repeated fields. Keep only unanimous
        // metadata and leave transport header checks above strict.
        final values = response.headers[name];
        if (values != null &&
            values.isNotEmpty &&
            values.every((value) => value == values.first)) {
          headers[name] = values.first;
        }
      }
    }
    return (body: body, headers: headers);
  } on _InvalidResponse {
    rethrow;
  } on TimeoutException {
    throw const FormatException('Истекло время ожидания ответа подписки.');
  } catch (_) {
    throw const FormatException(
      'Не удалось загрузить подписку. Проверьте соединение и HTTPS-ссылку.',
    );
  }
}
