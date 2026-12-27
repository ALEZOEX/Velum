import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

import 'fixtures/subscription_tls.dart';

void main() {
  late SubscriptionTls endpoint;
  setUpAll(() async {
    endpoint = await SubscriptionTls.bind();
    addTearDown(() => endpoint.server.close(force: true));
    endpoint.server.listen((request) async {
      final socket = await request.response.detachSocket(writeHeaders: false);
      final lines = List.generate(
        188,
        (i) => 'trojan://synthetic@192.0.2.3:443#Server-$i\n',
      );
      final prefix = utf8.encode(lines.take(2).join());
      final all = utf8.encode(lines.join());
      final gzipBody = GZipCodec(level: 0).encode(all);
      final rest = gzip.encode(all.sublist(prefix.length));
      final lead = gzip.encode(prefix);
      final path = request.uri.path;
      final compressed = path.startsWith('/gzip');
      final body = switch (path) {
        '/gzip' => gzipBody,
        '/gzip-joined' => [...lead, ...rest],
        '/gzip-leading-empty' => [...gzip.encode([]), ...lead, ...rest],
        '/gzip-trailing-empty' => [...lead, ...rest, ...gzip.encode([])],
        '/gzip-cut-second' => [...lead, ...rest.take(rest.length - 8)],
        '/gzip-crc' => [...lead, ...rest]..[lead.length - 8] ^= 1,
        '/gzip-cut-header' => [...lead, ...rest.take(4)],
        '/gzip-footer' => gzipBody.sublist(0, gzipBody.length - 8),
        // The gzip header and first uncompressed DEFLATE block header
        // take 10 + 5 bytes. Stop just after the second complete line.
        '/gzip-cut' ||
        '/gzip-close' ||
        '/gzip-short' => gzipBody.sublist(0, 15 + prefix.length),
        _ => prefix,
      };
      socket.write(
        'HTTP/1.1 ${path == '/partial' ? '206 Partial Content' : '200 OK'}\r\n'
        'Connection: close\r\n',
      );
      final length = switch (path) {
        '/short' => all.length,
        '/gzip-short' => gzipBody.length,
        _ => body.length,
      };
      if (path != '/gzip-close') socket.write('Content-Length: $length\r\n');
      if (compressed) socket.write('Content-Encoding: gzip\r\n');
      if (path == '/unknown') socket.write('Content-Encoding: unknown\r\n');
      socket.write('\r\n');
      socket.add(body);
      await socket.close();
    });
  });

  for (final path in [
    'gzip',
    'gzip-joined',
    'gzip-leading-empty',
    'gzip-trailing-empty',
  ]) {
    test('complete HTTPS $path returns all servers', () async {
      final rows = const LineSplitter().convert(await endpoint.fetch(path));
      expect(rows, hasLength(188));
      expect(rows.first, endsWith('#Server-0'));
      expect(rows.last, endsWith('#Server-187'));
    });
  }
  for (final path in [
    'short',
    'partial',
    'gzip-cut',
    'gzip-close',
    'gzip-short',
    'gzip-footer',
    'gzip-cut-second',
    'gzip-crc',
    'gzip-cut-header',
    'unknown',
  ]) {
    test('reject incomplete HTTPS subscription ($path)', () async {
      await expectLater(endpoint.fetch(path), throwsFormatException);
    });
  }
}
