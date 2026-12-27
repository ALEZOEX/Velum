import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

import 'fixtures/subscription_tls.dart';

void main() {
  final lines = List.generate(
    188,
    (i) => 'trojan://synthetic@192.0.2.3:443#Сервер-$i\n',
  );
  late SubscriptionTls endpoint;
  setUpAll(() async {
    endpoint = await SubscriptionTls.bind();
    addTearDown(() => endpoint.server.close(force: true));
    endpoint.server.listen((request) async {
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

  test('chunked HTTPS returns both gzip members in order', () async {
    expect(await endpoint.fetch('complete'), lines.join());
  });

  test('a correctly terminated two-profile response is complete', () async {
    expect(await endpoint.fetch('short-complete'), lines.take(2).join());
  });

  for (final path in ['missing-end', 'missing-terminator', 'partial-member']) {
    test('reject incomplete chunked gzip response ($path)', () async {
      await expectLater(endpoint.fetch(path), throwsFormatException);
    });
  }
}
