import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:velum/subscription_response.dart';

void main() {
  final lines = List.generate(
    188,
    (i) => 'trojan://synthetic@192.0.2.3:443#Сервер-$i\n',
  );
  late HttpServer server;
  late SecurityContext trustedContext;
  setUpAll(() async {
    final directory = await Directory.systemTemp.createTemp('velum-chunked-');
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
      final first = gzip.encode(utf8.encode(lines.take(2).join()));
      final rest = gzip.encode(utf8.encode(lines.skip(2).join()));
      socket.write(
        'HTTP/1.1 200 OK\r\n'
        'Connection: close\r\n'
        'Transfer-Encoding: chunked\r\n'
        'Content-Encoding: gzip\r\n\r\n',
      );
      void chunk(List<int> bytes) {
        socket.write('${bytes.length.toRadixString(16)}\r\n');
        socket.add(bytes);
        socket.write('\r\n');
      }

      switch (request.uri.path) {
        case '/complete':
          // Both gzip members share a chunk. Split the header and trailer.
          chunk(first.sublist(0, first.length - 1));
          chunk([first.last, rest.first]);
          chunk(rest.sublist(1, rest.length - 1));
          chunk([rest.last]);
          socket.write('0\r\n\r\n');
        case '/short-complete':
          chunk(first);
          socket.write('0\r\n\r\n');
        case '/missing-end':
          // The first two profiles alone form a complete, valid gzip member.
          chunk(first);
        case '/missing-terminator':
          chunk(first);
          socket.write('0\r\n');
        case '/partial-member':
          chunk(first);
          chunk(rest.sublist(0, rest.length - 1));
          socket.write('0\r\n\r\n');
      }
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

  test('chunked HTTPS returns both gzip members in order', () async {
    expect(await fetch('complete'), lines.join());
  });

  test('a correctly terminated two-profile response is complete', () async {
    expect(await fetch('short-complete'), lines.take(2).join());
  });

  for (final path in ['missing-end', 'missing-terminator', 'partial-member']) {
    test('reject incomplete chunked gzip response ($path)', () async {
      await expectLater(fetch(path), throwsFormatException);
    });
  }
}
