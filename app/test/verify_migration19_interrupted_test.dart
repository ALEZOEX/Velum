import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:velum/client.dart';

void main() {
  final original = utf8.encode(
    jsonEncode({
      'version': 1,
      'profiles': [
        {'uri': 'trojan://synthetic@192.0.2.1:443', 'name': 'Первый'},
      ],
      'settings': {'mtu': 1350},
    }),
  );
  late Directory directory;
  late File store;
  late File backup;
  late VelumClient client;

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('velum-v1-');
    addTearDown(() => directory.delete(recursive: true));
    store = File('${directory.path}/profiles.json');
    backup = File('${directory.path}/profiles.v1.backup.json');
    await store.writeAsBytes(original);
    client = VelumClient.android(
      directory: directory,
      request: (_, _) async => {'state': 'disconnected'},
    );
    addTearDown(() async {
      await client.shutdown();
      client.dispose();
    });
  });

  for (final written in [0, 12, original.indexOf(0xd0) + 1]) {
    test('v1 backup resumes after $written bytes', () async {
      // The previous launch opened the backup and stopped before flush.
      await backup.writeAsBytes(original.sublist(0, written));
      await client.initialize();

      expect(client.profiles.single.name, 'Первый');
      expect(client.settings['mtu'], 1350);
      expect(jsonDecode(await store.readAsString())['version'], 2);
      expect(await backup.readAsBytes(), original);
    });
  }

  test('migration preserves an unrelated earlier v1 backup', () async {
    const earlier = '{"version":1,"profiles":[]}';
    await backup.writeAsString(earlier);
    await client.initialize();

    expect(await backup.readAsString(), earlier);
    expect(jsonDecode(await store.readAsString())['version'], 2);
  });

  test('migration preserves a complete prefix without trailing LF', () async {
    await backup.writeAsBytes(original);
    await store.writeAsBytes([...original, 10]);
    await client.initialize();

    expect(await backup.readAsBytes(), original);
    expect(jsonDecode(await store.readAsString())['version'], 2);
  });

  test('migration never replaces a different partial file', () async {
    const other = '{"version":0';
    await backup.writeAsString(other);
    await client.initialize();

    expect(await backup.readAsString(), other);
  });

  if (!Platform.isWindows) {
    test('migration rejects a dangling backup symlink', () async {
      final missing = File('${directory.path}/missing');
      final link = await Link(backup.path).create(missing.path);
      await client.initialize();

      expect(await link.exists(), isTrue);
      expect(await missing.exists(), isFalse);
      expect(await store.readAsBytes(), original);
    });

    for (final source in [false, true]) {
      final name = source ? 'profiles' : 'backup';
      test('migration rejects a symlink for the $name file', () async {
        final target = File('${directory.path}/target');
        if (source) {
          await store.rename(target.path);
        } else {
          await target.writeAsBytes([]);
        }
        final link = Link(source ? store.path : backup.path);
        await link.create(target.path);
        await client.initialize();

        expect(await link.exists(), isTrue);
        expect(await target.readAsBytes(), source ? original : isEmpty);
        if (source) {
          expect(await backup.exists(), isFalse);
        } else {
          expect(await store.readAsBytes(), original);
        }
      });
    }
  }
}
