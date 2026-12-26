import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:velum/client.dart';
import 'package:velum/imports.dart';
import 'package:velum/mobile_probes.dart';

class _Socket extends Fake implements Socket {
  bool destroyed = false;

  @override
  void destroy() => destroyed = true;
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

  test('188 → 2 → 188 cannot revive a recommendation after another listener prunes history', () async {
    final rows = List.generate(
      188,
      (i) => parseProfile(
        'trojan://synthetic@node${i % 2}.invalid:443?sni=s$i.invalid#Row$i',
        subscriptionId: 'fixture',
      ),
    );
    client.profiles.addAll(rows);
    final calls = <(String, int)>[];
    Future<ConnectionTask<Socket>> connect(String host, int port) async {
      calls.add((host, port));
      return ConnectionTask.fromSocket(Future<Socket>.value(_Socket()), () {});
    }

    final picker = MobileProbes(client, connect: connect);
    addTearDown(picker.dispose);
    final probes = MobileProbes(client, connect: connect);
    addTearDown(probes.dispose);
    await probes.start(rows);
    expect(calls, [('node0.invalid', 443), ('node1.invalid', 443)]);
    expect(picker.summary(rows), (total: 2, answered: 2, failed: 0));
    expect(probes.best(rows), isNotNull);

    client.profiles
      ..clear()
      ..add(parseProfile('socks5://other.invalid:1080'))
      ..add(parseProfile('socks5://backup.invalid:1080'));
    client.notifyListeners();
    client.profiles
      ..clear()
      ..addAll(rows);
    client.notifyListeners();
    expect(probes.summary(rows), (total: 2, answered: 0, failed: 0));
    expect(probes.best(rows), isNull);
  });

  testWidgets(
    'filtered retry forgets removed servers in the frozen TCP order',
    (tester) async {
      final rows = List.generate(
        188,
        (i) => parseProfile(
          'socks5://node$i.invalid:1080#Row$i',
          subscriptionId: 'fixture',
        ),
      );
      client.profiles.addAll(rows);
      final first = rows.first;
      final removed = rows.last;
      final pending = Completer<Socket>();
      final probes = MobileProbes(
        client,
        connect: (host, _) async => ConnectionTask.fromSocket(
          host == removed.server
              ? Future<Socket>.value(_Socket())
              : pending.future,
          () {},
        ),
      );
      addTearDown(probes.dispose);
      await probes.start([removed]);
      final retry = probes.start(rows.take(187));
      final visible = [first, removed];
      probes.sort(visible);
      expect(visible.first, removed);

      client.profiles.removeLast();
      client.notifyListeners();
      client.profiles.add(removed);
      client.notifyListeners();
      expect(probes.running, isTrue);
      expect(probes.label(removed), isNull);
      probes.sort(visible);
      expect(visible.first, first);

      probes.cancel();
      pending.complete(_Socket());
      await tester.pump();
      await retry;
      expect(probes.best(rows), isNull);
    },
  );

  testWidgets(
    'late connections after reconnect and timeout cannot change the retry',
    (tester) async {
      final row = parseProfile('socks5://node.invalid:1080');
      client.profiles.add(row);
      final tasks = <Completer<ConnectionTask<Socket>>>[];
      final probes = MobileProbes(
        client,
        connect: (_, _) {
          final task = Completer<ConnectionTask<Socket>>();
          tasks.add(task);
          return task.future;
        },
      );
      addTearDown(probes.dispose);
      final interrupted = probes.start([row]);
      client
        ..state = 'reconnecting'
        ..notifyListeners();
      expect(probes.running, isFalse);
      expect(probes.label(row), isNull);
      client
        ..state = 'disconnected'
        ..notifyListeners();
      final timedOut = probes.start([row]);
      await tester.pump(const Duration(seconds: 3));
      await Future.wait([interrupted, timedOut]);
      expect(probes.failed(row), isTrue);
      expect(probes.best([row]), isNull);

      final retry = probes.start([row]);
      expect(tasks, hasLength(3));
      for (final task in tasks.take(2)) {
        final socket = _Socket();
        var cancelled = false;
        task.complete(
          ConnectionTask.fromSocket(
            Future<Socket>.value(socket),
            () => cancelled = true,
          ),
        );
        await tester.pump();
        expect(cancelled, isTrue);
        expect(socket.destroyed, isTrue);
        expect(probes.running, isTrue);
        expect(probes.completed, 0);
      }
      tasks.last.complete(
        ConnectionTask.fromSocket(Future<Socket>.value(_Socket()), () {}),
      );
      await tester.pump();
      await retry;
      expect(probes.best([row]), row);
      expect(probes.failed(row), isFalse);
    },
  );
}
