import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:velum/client.dart';
import 'package:velum/mobile_probes.dart';

class _Socket extends Fake implements Socket {
  @override
  void destroy() {}
}

class _Row extends Profile {
  _Row(int index)
    : super('socks5://node$index.invalid:1080', 'Node$index', id: '$index');

  int reads = 0;

  @override
  String get uri {
    reads++;
    return super.uri;
  }
}

void main() {
  late VelumClient client;
  setUp(() {
    client = VelumClient.android(
      directory: Directory('unused'),
      request: (_, _) => throw StateError('Unexpected platform request'),
    )..state = 'disconnected';
    addTearDown(client.dispose);
  });

  for (final size in [188, 500]) {
    test(
      'unchanged $size rows skip key extraction during and after a batch',
      () async {
        final rows = List.generate(size, _Row.new);
        client.profiles.addAll(rows);
        final pending = Completer<Socket>();
        final probes = MobileProbes(
          client,
          connect: (_, _) async =>
              ConnectionTask.fromSocket(pending.future, () {}),
        );
        addTearDown(probes.dispose);
        final batch = probes.start([rows.last]);

        int readsOnNotifications() {
          client.notifyListeners();
          for (final row in rows) {
            row.reads = 0;
          }
          for (var i = 0; i < 100; i++) {
            client.notifyListeners();
          }
          return rows.fold<int>(0, (n, row) => n + row.reads);
        }

        final runningReads = readsOnNotifications();
        pending.complete(_Socket());
        await batch;
        final completedReads = readsOnNotifications();
        expect(probes.best(rows), rows.last);
        expect([runningReads, completedReads], [0, 0]);

        client.profiles.last = Profile(
          'socks5://replacement.invalid:1080',
          'Node',
          id: rows.last.id,
        );
        client.notifyListeners();
        expect(probes.label(rows.last), isNull);
        expect(probes.best(rows), isNull);
      },
    );
  }

  for (final change in ['subscription', 'state', 'removal']) {
    test('a $change change cancels a batch after validation', () async {
      final row = _Row(1);
      client.profiles.add(row);
      final pending = Completer<Socket>();
      final probes = MobileProbes(
        client,
        connect: (_, _) async =>
            ConnectionTask.fromSocket(pending.future, () {}),
      );
      addTearDown(probes.dispose);
      final batch = probes.start([row]);
      client.notifyListeners();
      switch (change) {
        case 'state':
          client.state = 'reconnecting';
        case 'removal':
          client.profiles.clear();
        case 'subscription':
          client.profiles[0] = Profile(
            row.uri,
            row.name,
            id: row.id,
            subscriptionId: 'other',
          );
      }
      client.notifyListeners();
      expect(probes.running, isFalse);
      pending.complete(_Socket());
      await batch;
      expect(probes.label(row), isNull);
      expect(probes.best(client.profiles), isNull);
    });
  }
}
