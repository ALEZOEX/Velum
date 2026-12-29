import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:velum/client.dart';

import 'fixtures/subscription_http.dart';

// Simulate storage becoming unavailable just before or after replacement.
class _InterruptedFile extends Fake implements File {
  _InterruptedFile(this.file, this.beforeRename);
  final File file;
  final bool beforeRename;
  bool renamed = false;

  @override
  Future<RandomAccessFile> open({FileMode mode = FileMode.read}) =>
      file.open(mode: mode);

  @override
  Future<File> rename(String newPath) async {
    if (beforeRename) throw const FileSystemException('rename failed');
    final result = await file.rename(newPath);
    renamed = true;
    return result;
  }

  @override
  Future<bool> exists() async {
    if (renamed) throw const FileSystemException('storage offline');
    return file.exists();
  }

  @override
  Future<FileSystemEntity> delete({bool recursive = false}) =>
      file.delete(recursive: recursive);
}

void main() {
  late Directory directory;
  late File store;
  VelumClient open() {
    final client = VelumClient.android(
      directory: directory,
      request: (method, body) async {
        if (method == 'forgetSource') {
          expect(body!['source'], matches(RegExp(r'^[a-f0-9]{16}$')));
          return {'forgotten': true};
        }
        return {'state': 'disconnected'};
      },
    );
    addTearDown(() async {
      await client.shutdown();
      client.dispose();
    });
    return client;
  }

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('velum-storage-race-');
    addTearDown(() => directory.delete(recursive: true));
    store = File('${directory.path}/profiles.json');
    await store.writeAsString(
      jsonEncode({
        'version': 2,
        'subscriptions': [
          for (final id in ['old', 'keep'])
            {
              'id': id,
              'title': id,
              'url': id == 'keep' ? subscriptionTestUrl : 'https://old.invalid',
            },
        ],
        'profiles': [
          {'uri': 'trojan://fake@192.0.2.1:443#Old', 'subscriptionId': 'old'},
          for (var i = 0; i < 193; i++)
            {
              'uri': 'trojan://fake@192.0.2.2:443?sni=front-$i.invalid#Same',
              'subscriptionId': 'keep',
              'favorite': i == 17,
            },
        ],
        'selected': 193,
      }),
    );
  });

  Future<void> checkRestart(VelumClient client, {bool deleted = true}) async {
    final restored = open();
    await restored.initialize();
    for (final state in [client, restored]) {
      expect(state.subscriptions.map((s) => s.id), [
        if (!deleted) 'old',
        'keep',
      ]);
      expect(
        state.profiles
            .where((p) => p.subscriptionId == 'keep')
            .map((p) => p.sni),
        [for (var i = 0; i < 193; i++) 'front-$i.invalid'],
      );
      expect(state.profiles, hasLength(deleted ? 193 : 194));
      expect(state.profiles[state.selected].sni, 'front-192.invalid');
      expect(
        state.profiles.where((p) => p.favorite).single.sni,
        'front-17.invalid',
      );
      expect(state.settings['mtu'], 1350);
    }
  }

  test('startup, deletion and settings writes share the same queue', () async {
    final client = open();
    await Future.wait([
      client.initialize(),
      client.removeSubscription('old'),
      client.saveSettings({'mtu': 1350}),
    ]);
    await checkRestart(client);
  });

  test('failed startup read blocks an already queued edit', () async {
    const damaged = '{"version":2,"profiles":[';
    await store.writeAsString(damaged);
    final client = open();
    await Future.wait([
      client.initialize(),
      expectLater(client.saveSettings({'mtu': 1350}), throwsFormatException),
    ]);
    expect(await store.readAsString(), damaged);
  });

  Future<void> interrupt(Future<void> Function() save, bool before) {
    final outer = Zone.current;
    return IOOverrides.runZoned(
      save,
      createFile: (path) {
        final file = outer.run(() => File(path));
        return path.endsWith('.tmp') ? _InterruptedFile(file, before) : file;
      },
    );
  }

  test('failed approval of a shorter list preserves all 193 rows', () async {
    final client = open();
    await client.initialize();
    final review = await HttpOverrides.runZoned(
      () => client.previewSubscription(client.subscriptions.last),
      createHttpClient: (_) => SubscriptionHttp(
        'trojan://fake@192.0.2.2:443?sni=front-0.invalid#Same',
      ),
    );
    expect(review.shrinks, isTrue);
    await Future.wait([
      expectLater(
        interrupt(review.apply, true),
        throwsA(isA<FileSystemException>()),
      ),
      client.saveSettings({'mtu': 1350}),
    ]);
    await checkRestart(client, deleted: false);
  });

  for (final before in [true, false]) {
    final stage = before ? 'before' : 'after';
    test('failure $stage rename preserves committed state', () async {
      final client = open();
      await client.initialize();
      final deletion = interrupt(
        () => client.removeSubscription('old'),
        before,
      );
      await Future.wait([
        if (before)
          expectLater(deletion, throwsA(isA<FileSystemException>()))
        else
          deletion,
        client.saveSettings({'mtu': 1350}),
      ]);
      await checkRestart(client, deleted: !before);
    });
  }
}
