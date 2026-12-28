import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:archive/archive.dart' show GZipDecoderWeb, InputMemoryStream;

import 'imports.dart';

const _idleTimeout = Duration(seconds: 10);
_InvalidResponse _tooLarge(int limit) =>
    _InvalidResponse('Подписка больше ${limit ~/ (1024 * 1024)} МБ.');
const _incomplete = _InvalidResponse('Сервер вернул неполный ответ подписки.');

// Only our own diagnostics may be shown or saved. Even a FormatException
// from the transport can contain a private subscription URL or body.
class _InvalidResponse extends FormatException {
  const _InvalidResponse(super.message);
}

// Stop expansion synchronously, including when a peer sends one very dense
// chunk and keeps the response open. Do not retain these intermediate bytes.
class _InflateBudget implements Sink<List<int>> {
  _InflateBudget(this.limit) : remaining = limit;

  final int limit;
  int remaining;

  @override
  void add(List<int> data) {
    if (data.length > remaining) throw _tooLarge(limit);
    remaining -= data.length;
  }

  @override
  void close() {}
}

// dart:io can reject a valid next member if a single call to zlib spans
// two members, even when it reads just one byte of the next header. Split
// before possible headers (including a trailing 0x1f). A false match only
// changes chunking. All bytes still count against one expansion budget,
// and the complete original response is verified separately below.
void _guardGzipChunk(ByteConversionSink guard, List<int> chunk) {
  var start = 0;
  for (var i = 1; i < chunk.length; i++) {
    if (chunk[i] == 0x1f && (i + 1 == chunk.length || chunk[i + 1] == 0x8b)) {
      guard.addSlice(chunk, start, i, false);
      start = i;
    }
  }
  if (chunk.isNotEmpty) guard.addSlice(chunk, start, chunk.length, false);
}

Future<String> _readBody(
  StreamIterator<List<int>> chunks, {
  required int limit,
  required bool compressed,
  required int? length,
}) async {
  final wire = BytesBuilder();
  final guard = compressed
      ? gzip.decoder.startChunkedConversion(_InflateBudget(limit))
      : null;
  while (await chunks.moveNext()) {
    final chunk = chunks.current;
    if (chunk.length > limit - wire.length) throw _tooLarge(limit);
    wire.add(chunk);
    try {
      if (guard != null) _guardGzipChunk(guard, chunk);
    } on _InvalidResponse {
      rethrow;
    } on FormatException {
      throw _incomplete;
    }
  }
  if (length != null && length != wire.length) throw _incomplete;
  try {
    guard?.close();
  } on _InvalidResponse {
    rethrow;
  } catch (_) {
    throw _incomplete;
  }
  return _decodeBody(wire.takeBytes(), compressed, limit);
}

// Keep the worker independent of the client, request URL and headers.
Future<String> _decodeBody(Uint8List data, bool compressed, int limit) async {
  String decode() {
    final bytes = compressed ? _verifyGzip(data, limit) : data;
    final String body;
    try {
      body = utf8.decode(bytes);
    } on FormatException {
      throw const _InvalidResponse('Ожидается подписка в UTF-8.');
    }
    if (body.trim().isEmpty) {
      throw const _InvalidResponse('Сервер вернул пустой ответ подписки.');
    }
    return body;
  }

  if (data.length > maxImportBytes || (compressed && limit > maxImportBytes)) {
    return Isolate.run(decode);
  }
  return decode();
}

Uint8List _verifyGzip(Uint8List data, int limit) {
  if (data.length < 20 || data[0] != 0x1f || data[1] != 0x8b || data[2] != 8) {
    throw _incomplete;
  }
  try {
    // dart:io may finish a truncated stream without reporting an error.
    // Use the portable decoder to require a complete DEFLATE stream, CRC
    // and size for EACH member. Its lazy reader bounds the second pass too.
    final reader = const GZipDecoderWeb().decodeLazy(
      InputMemoryStream(data),
      verify: true,
    );
    final body = reader.readBytes(limit + 1).toUint8List();
    if (body.length > limit) throw _tooLarge(limit);
    return body;
  } on _InvalidResponse {
    rethrow;
  } catch (_) {
    throw _incomplete;
  }
}

// Keep absent (null) distinct from present but unusable (''). The allowed
// alphabet covers Base64 and routing links, excluding comma-joined fields.
String? _routingHeader(HttpHeaders headers) {
  try {
    final value = headers.value('routing');
    if (value == null) return null;
    if (value.length > 16 * 1024 ||
        value.contains(RegExp(r'[^A-Za-z0-9+/_=:-]'))) {
      return '';
    }
    return value;
  } on HttpException {
    // Even identical repeats are ambiguous for a routing instruction.
    return '';
  }
}

/// The caller owns [client] and closes it on completion or shutdown.
Future<({String body, Map<String, String> headers})> fetchSubscriptionResponse(
  HttpClient client,
  Uri source,
  String userAgent, {
  bool fullXray = false,
}) async {
  final limit = fullXray ? maxFullXrayBytes : maxImportBytes;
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
      final encoding = header(HttpHeaders.contentEncodingHeader)
          ?.trim()
          .toLowerCase();
      compressed = encoding == 'gzip' || encoding == 'x-gzip';
      if (!compressed && encoding != null && encoding != 'identity') {
        throw const _InvalidResponse(
          'Неподдерживаемое сжатие ответа подписки.',
        );
      }
      final declared = header(HttpHeaders.contentLengthHeader);
      length = declared == null ? null : int.parse(declared);
      if (length != null && length > limit) throw _tooLarge(limit);
    } catch (_) {
      // Reading repeated transport headers can itself throw before we listen.
      await response.listen(null).cancel();
      rethrow;
    }

    final chunks = StreamIterator(response.timeout(_idleTimeout));
    final String body;
    try {
      body = await _readBody(
        chunks,
        limit: limit,
        compressed: compressed,
        length: length,
      ).timeout(const Duration(seconds: 30));
    } finally {
      await chunks.cancel();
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
    final routing = _routingHeader(response.headers);
    if (routing != null) headers['routing'] = routing;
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
