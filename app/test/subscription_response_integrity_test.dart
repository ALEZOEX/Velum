import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:velum/subscription_response.dart';

void main() {
  late HttpServer server;
  late SecurityContext trustedContext;
  setUpAll(() async {
    final directory = await Directory.systemTemp.createTemp('velum-integrity-');
    addTearDown(() => directory.delete(recursive: true));
    final cert = '${directory.path}/cert.pem';
    final key = '${directory.path}/key.pem';
    final generated = await Process.run('openssl', [
      'req',
      '-x509',
      '-newkey',
      'ec',
      '-pkeyopt',
      'ec_paramgen_curve:P-256',
      '-nodes',
      '-keyout',
      key,
      '-out',
      cert,
      '-days',
      '1',
      '-subj',
      '/CN=localhost',
      '-addext',
      'subjectAltName=IP:127.0.0.1',
    ]);
    expect(generated.exitCode, 0);
    final serverContext = SecurityContext()
      ..useCertificateChain(cert)
      ..usePrivateKey(key);
    trustedContext = SecurityContext(withTrustedRoots: true)
      ..setTrustedCertificates(cert);
    server = await HttpServer.bindSecure(
      InternetAddress.loopbackIPv4,
      0,
      serverContext,
    );
    addTearDown(() => server.close(force: true));
    server.listen((request) async {
      final socket = await request.response.detachSocket(writeHeaders: false);
      final lines = List.generate(
        188,
        (i) => 'trojan://synthetic@192.0.2.3:443#Server-$i\n',
      );
      final prefix = utf8.encode(lines.take(2).join());
      final all = utf8.encode(lines.join());
      final gzipBody = GZipCodec(level: 0).encode(all);
      final path = request.uri.path;
      final compressed = path.startsWith('/gzip');
      final body = switch (path) {
        '/gzip' => gzipBody,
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
      socket.write('\r\n');
      socket.add(body);
      await socket.close();
    });
  });
  Future<String> fetch(String path) async {
    final client = HttpClient(context: trustedContext)
      ..findProxy = (_) => 'DIRECT';
    try {
      final result = await fetchSubscriptionResponse(
        client,
        Uri.parse('https://127.0.0.1:${server.port}/$path'),
        'test',
      );
      return result.body;
    } finally {
      client.close(force: true);
    }
  }

  test('complete HTTPS gzip returns all servers', () async {
    expect(const LineSplitter().convert(await fetch('gzip')), hasLength(188));
  });
  for (final path in [
    'short',
    'partial',
    'gzip-cut',
    'gzip-close',
    'gzip-short',
    'gzip-footer',
  ]) {
    test('reject incomplete HTTPS subscription ($path)', () async {
      await expectLater(fetch(path), throwsFormatException);
    });
  }
}
