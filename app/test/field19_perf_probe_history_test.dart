import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:velum/client.dart';
import 'package:velum/imports.dart';
import 'package:velum/mobile_probes.dart';

class _Socket extends Fake implements Socket {
  @override
  void destroy() {}
}

void main() {
  testWidgets('a nested server page cannot supply a TCP recommendation to '
      'a failed batch on the previous page', (tester) async {
    final client = VelumClient.android(
      directory: Directory('unused'),
      request: (_, _) => throw StateError('Unexpected platform request'),
    )..state = 'disconnected';
    addTearDown(client.dispose);
    final first = parseProfile('socks5://first.invalid:1080#First');
    final last = parseProfile('socks5://last.invalid:1080#Last');
    client.profiles.addAll([first, last]);
    final pending = Completer<Socket>();
    final outer = MobileProbes(
      client,
      connect: (host, _) async {
        if (host == first.server) throw const SocketException('refused');
        return ConnectionTask.fromSocket(pending.future, () {});
      },
    );
    addTearDown(outer.dispose);
    final batch = outer.start(client.profiles);
    await tester.pump();
    expect(outer.failed(first), isTrue);
    expect(outer.running, isTrue);

    // Opening the subscription pushes another list with the same client.
    final inner = MobileProbes(
      client,
      connect: (_, _) async => ConnectionTask.fromSocket(
        Future<Socket>.value(_Socket()),
        () {},
      ),
    );
    addTearDown(inner.dispose);
    await inner.start([first]);
    expect(inner.best([first]), first);

    pending.completeError(const SocketException('refused'));
    await tester.pump();
    await batch;
    expect(outer.best(client.profiles), isNull);
    expect(outer.latestMs(first), isNull);
  });
}
