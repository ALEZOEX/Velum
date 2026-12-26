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

// dart:io checks the gzip CRC when present, but may accept a missing trailer.
// Check both trailer fields against the decoded bytes for a single gzip member.
void _verifyGzip(Uint8List wire, Uint8List body) {
  if (wire.length < 18 || wire[0] != 0x1f || wire[1] != 0x8b) {
    throw _incomplete;
  }
  final trailer = ByteData.sublistView(wire, wire.length - 8);
  if (trailer.getUint32(4, Endian.little) != body.length) throw _incomplete;
  var crc = 0xffffffff;
  for (final byte in body) {
    crc = (crc >>> 8) ^ _crc32Table[(crc ^ byte) & 0xff];
  }
  if (trailer.getUint32(0, Endian.little) != (crc ^ 0xffffffff)) {
    throw _incomplete;
  }
}

final _crc32Table = List<int>.generate(256, (value) {
  for (var i = 0; i < 8; i++) {
    value = (value >>> 1) ^ (value.isOdd ? 0xedb88320 : 0);
  }
  return value;
});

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
    // The automatic gzip decoder can finish successfully on a truncated stream.
    client.autoUncompress = false;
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
    final int? length;
    final bool compressed;
    try {
      // A 200 response can still describe a fragment of the feed.
      if (header(HttpHeaders.contentRangeHeader) != null) throw _incomplete;
      compressed =
          header(HttpHeaders.contentEncodingHeader)?.toLowerCase() == 'gzip';
      final declared = header(HttpHeaders.contentLengthHeader);
      length = declared == null ? null : int.parse(declared);
      if (length != null && length > maxImportBytes) throw _tooLarge;
    } catch (_) {
      // Reading repeated transport headers can itself throw before we listen.
      await response.listen(null).cancel();
      rethrow;
    }

    // Limit both the wire bytes and the decoded data, even for chunked feeds.
    final wire = BytesBuilder();
    Stream<List<int>> stream = response.timeout(_idleTimeout);
    if (compressed) {
      stream = stream
          .map((chunk) {
            if (chunk.length > maxImportBytes - wire.length) throw _tooLarge;
            wire.add(chunk);
            return chunk;
          })
          .transform(gzip.decoder);
    }
    final chunks = StreamIterator(stream);
    final Uint8List bytes;
    try {
      bytes = await _readBody(chunks).timeout(const Duration(seconds: 30));
    } finally {
      await chunks.cancel();
    }
    if (length != null && length != (compressed ? wire.length : bytes.length)) {
      throw _incomplete;
    }
    if (compressed) _verifyGzip(wire.takeBytes(), bytes);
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
