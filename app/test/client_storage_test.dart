import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:velum/client.dart';

void main() {
  late Directory directory;
  late VelumClient client;
  setUp(() async {
    directory = await Directory.systemTemp.createTemp('velum-storage-');
    client = VelumClient(directory: directory);
  });
  tearDown(() async {
    client.dispose();
    await directory.delete(recursive: true);
  });
  test(
    'Migrates old profiles without changing names, selection or exclusions',
    () async {
      final original = jsonEncode({
        'profiles': [
          {'uri': 'hy2://test@192.0.2.1:443#Remote', 'name': 'My chosen label'},
          {'uri': 'trojan://test@192.0.2.2:443', 'name': 'Second'},
        ],
        'selected': 1,
        'exclusions': 'example.org',
      });
      await File('${directory.path}/profiles.json').writeAsString(original);
      await client.initialize();
      expect(client.profiles.first.name, 'My chosen label');
      expect(client.selected, 1);
      expect(client.exclusions, 'example.org');
      expect(client.settings['autoConnect'], false);
      expect(
        await File('${directory.path}/profiles.v1.backup.json').readAsString(),
        original,
      );
      if (Platform.isLinux || Platform.isMacOS) {
        for (final name in ['profiles.json', 'profiles.v1.backup.json']) {
          expect(
            (await File('${directory.path}/$name').stat()).mode & 0x1ff,
            0x180,
            reason: '$name must remain private on POSIX filesystems',
          );
        }
      }
    },
  );
  test('v1 migration preserves settings, duplicate entries and subscriptions across restarts', () async {
    final oldSettings = {
      'themeId': 'cyber-orchid',
      'mode': 'tun',
      'mtu': 1350,
      'ipv6': false,
      'routeMode': 'rules',
      'rules': [
        {'action': 'direct', 'type': 'domain', 'value': 'example.org'},
      ],
    };
    const uri = 'hy2://fake@192.0.2.1:443#First';
    final original = jsonEncode({
      'version': 1,
      'profiles': [
        {'uri': uri, 'name': 'Первый', 'favorite': true},
        {'uri': uri, 'name': 'Второй', 'customName': true},
        {'uri': 'trojan://fake@192.0.2.2:443', 'subscriptionId': 's'},
      ],
      'subscriptions': [
        {'id': 's', 'url': 'https://example.invalid/sub', 'title': 'Подписка'},
      ],
      'selected': 1,
      'settings': oldSettings,
      'exclusions': 'example.org\n192.0.2.0/24',
    });
    final store = File('${directory.path}/profiles.json');
    final backup = File('${directory.path}/profiles.v1.backup.json');
    await store.writeAsString(original);
    String? migrated;
    for (var start = 0; start < 2; start++) {
      await client.shutdown();
      client.dispose();
      client = VelumClient(
        directory: directory,
        proxyManager: UnsupportedSystemProxyManager(
          configDirectory: directory,
          reason: 'test',
        ),
        daemonRequest: (_, _) async => {'state': 'disconnected'},
      );
      await client.initialize();
      expect(client.profiles.map((p) => p.id).toSet(), hasLength(3));
      expect(client.profiles.first.favorite, isTrue);
      expect(client.profiles[client.selected].name, 'Второй');
      expect(client.profiles[client.selected].customName, isTrue);
      expect(
        client.profiles.last.subscriptionId,
        client.subscriptions.single.id,
      );
      expect(client.subscriptions.single.url, 'https://example.invalid/sub');
      expect(client.exclusions, 'example.org\n192.0.2.0/24');
      for (final entry in oldSettings.entries) {
        expect(client.settings[entry.key], entry.value);
      }
      final saved = await store.readAsString();
      expect(jsonDecode(saved)['version'], 2);
      migrated ??= saved;
      expect(saved, migrated);
      expect(await backup.readAsString(), original);
    }
  });
  test('Backup roundtrip keeps favorite, custom name and selection; invalid backup is atomic', () async {
    await client.importText(
      'hy2://test@192.0.2.1:443#First\ntrojan://test@192.0.2.2:443#Second',
    );
    await client.rename(0, 'Personal');
    await client.toggleFavorite(0);
    await client.select(1);
    await client.saveSettings({
      'theme': 'dark',
      'rules': [
        {'type': 'domain', 'value': 'example.org', 'action': 'direct'},
      ],
    });
    final backup = client.exportBackup();
    await client.remove(0);
    await client.restoreBackup(backup);
    expect(client.profiles.length, 2);
    expect(client.profiles.first.favorite, true);
    expect(client.profiles.first.name, 'Personal');
    expect(client.selected, 1);
    expect(client.settings['theme'], 'dark');
    final invalid = jsonDecode(backup) as Map<String, dynamic>;
    invalid['settings']['proxyPort'] = 22;
    await expectLater(
      client.restoreBackup(jsonEncode(invalid)),
      throwsFormatException,
    );
    expect(client.exportBackup(), backup);
  });
  test(
    'Selection and queued favorite updates survive concurrent writes',
    () async {
      await client.importText(
        'hy2://test@192.0.2.1:443#First\ntrojan://test@192.0.2.2:443#Second',
      );
      await Future.wait([
        client.toggleFavorite(0),
        client.rename(1, 'Changed'),
      ]);
      expect(client.profiles.first.favorite, true);
      expect(client.profiles.last.name, 'Changed');
      expect(client.filteredProfiles(query: 'changed').single.name, 'Changed');
      expect(client.filteredProfiles(favoritesOnly: true).single.name, 'First');
    },
  );
  test(
    'Unreadable future-version store is preserved until explicit recovery',
    () async {
      const raw = '{"version":99,"profiles":[]}';
      final store = File('${directory.path}/profiles.json');
      await store.writeAsString(raw);
      await client.initialize();
      await expectLater(
        client.importText('trojan://test@192.0.2.1:443'),
        throwsFormatException,
      );
      expect(await store.readAsString(), raw);
      final backup = jsonEncode({
        'format': 'velum-backup',
        'version': 2,
        'profiles': [],
        'selected': 0,
      });
      await client.restoreBackup(backup);
      await client.importText('trojan://test@192.0.2.1:443');
      expect(client.profiles.length, 1);
    },
  );
  test('Appearance and provider announcement survive backup restore', () async {
    await client.saveSettings({
      'themeId': 'cyber-orchid',
      'patternId': 'hex-grid',
      'patternIntensity': 42,
    });
    client.subscriptions.add(
      const Subscription(
        id: 'sub',
        url: 'https://example.invalid/sub',
        title: 'Provider',
        announceText: 'Provider message',
      ),
    );
    final backup = client.exportBackup();
    await client.restoreBackup(backup);
    expect(client.settings['themeId'], 'cyber-orchid');
    expect(client.settings['patternId'], 'hex-grid');
    expect(client.settings['patternIntensity'], 42);
    expect(client.subscriptions.single.announceText, 'Provider message');
    await expectLater(
      client.saveSettings({'patternIntensity': 101}),
      throwsFormatException,
    );
    expect(client.settings['patternIntensity'], 42);
  });
}
