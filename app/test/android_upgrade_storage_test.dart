import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:velum/client.dart';

void main() {
  late Directory directory;
  late File store;
  late File backup;
  const first = 'hy2://synthetic@192.0.2.1:443#First';
  const second = 'trojan://synthetic@192.0.2.2:443#Second';
  final original = jsonEncode({
    'version': 1,
    'profiles': [
      {'uri': first},
      {'uri': second, 'name': 'Мой сервер', 'favorite': true},
    ],
    'selected': 1,
    'settings': {'mtu': 1350},
  });

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('velum-android-upgrade-');
    addTearDown(() => directory.delete(recursive: true));
    store = File('${directory.path}/profiles.json');
    backup = File('${directory.path}/profiles.v1.backup.json');
  });

  Future<void> launch(Future<void> Function(VelumClient) check) async {
    final client = VelumClient.android(
      directory: directory,
      request: (_, _) async => {'state': 'disconnected'},
    );
    try {
      await client.initialize();
      await check(client);
    } finally {
      await client.shutdown();
      client.dispose();
    }
  }

  test('Android migrates v1 and retains edits across a v2 restart', () async {
    await store.writeAsString(original);
    await launch((client) async {
      expect(client.profiles.map((p) => p.uri), [first, second]);
      expect(client.profiles[client.selected].name, 'Мой сервер');
      expect(await backup.readAsString(), original);
      expect(jsonDecode(await store.readAsString())['version'], 2);
      await client.rename(client.selected, 'После обновления');
    });
    final updated = await store.readAsBytes();
    await launch((client) async {
      expect(client.profiles.map((p) => p.uri), [first, second]);
      final selected = client.profiles[client.selected];
      expect(selected.name, 'После обновления');
      expect(selected.favorite, isTrue);
      expect(client.settings['mtu'], 1350);
      expect(client.settings['mode'], 'tun');
    });
    expect(await store.readAsBytes(), updated);
    expect(await backup.readAsString(), original);
  });

  test('Android protects damaged v2 and the existing v1 backup', () async {
    const damaged = '{"version":2,"profiles":[';
    await store.writeAsString(damaged);
    await backup.writeAsString(original);
    await launch((client) async {
      expect(client.message, isNotEmpty);
      await expectLater(client.importText(first), throwsFormatException);
    });
    expect(await store.readAsString(), damaged);
    expect(await backup.readAsString(), original);

    // Simulate manual recovery followed by another migration.
    await store.writeAsString('${await backup.readAsString()}\n');
    await launch((client) async {
      expect(client.profiles.map((p) => p.uri), [first, second]);
      expect(client.selected, 1);
    });
    expect(await backup.readAsString(), original);
  });

  test('Android can reopen migrated v1 profiles with colliding IDs', () async {
    final longId = 'x' * 100;
    final ids = [
      'a',
      'a-legacy-2',
      'a',
      'b',
      'b',
      'b-legacy-4',
      longId,
      longId,
      'c',
      'c',
      'legacy-2-0',
    ];
    final source = jsonEncode({
      'version': 1,
      'subscriptions': [
        {'id': 's', 'url': 'https://example.invalid/sub', 'title': 'Test'},
      ],
      'profiles': [
        for (var i = 0; i < ids.length; i++)
          {
            'uri': i.isEven ? first : second,
            'id': ids[i],
            'name': 'Server $i',
            if (i == 2) 'subscriptionId': 's',
          },
      ],
      'selected': 2,
    });
    await store.writeAsString(source);
    List<String>? migrated;
    for (var start = 0; start < 2; start++) {
      await launch((client) async {
        expect(client.profiles, hasLength(ids.length));
        expect(client.selected, 2);
        final selected = client.profiles[client.selected];
        expect(selected.name, 'Server 2');
        expect(selected.subscriptionId, client.subscriptions.single.id);
        final current = client.profiles.map((p) => p.id).toList();
        migrated ??= current;
        expect(current, migrated);
      });
    }
    expect(migrated!.toSet(), hasLength(ids.length));
    expect(migrated![1], 'a-legacy-2');
    expect(migrated![5], 'b-legacy-4');
    expect(migrated![6], longId);
    expect(migrated![9], 'c-legacy-9');
    expect(migrated![10], 'legacy-2-0');
    expect(await backup.readAsString(), source);
  });

  test('Android rejects duplicate IDs in v2 without rewriting it', () async {
    final source = jsonEncode({
      'version': 2,
      'profiles': [
        {'uri': first, 'id': 'a'},
        {'uri': second, 'id': 'a'},
      ],
    });
    await store.writeAsString(source);
    await launch((client) async {
      expect(client.profiles, isEmpty);
      expect(client.message, contains('Повторный идентификатор'));
      await expectLater(client.importText(first), throwsFormatException);
    });
    expect(await store.readAsString(), source);
    expect(await backup.exists(), isFalse);
  });
}
