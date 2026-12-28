import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:velum/client.dart';

void main() {
  late VelumClient client;
  const first = 'trojan://fake@192.0.2.1:443#First';
  const next = 'trojan://fake@192.0.2.2:443#Next';
  const stale = 'trojan://fake@192.0.2.3:443#Stale';

  setUp(() async {
    final directory = await Directory.systemTemp.createTemp('velum-edit-');
    addTearDown(() => directory.delete(recursive: true));
    client = VelumClient(directory: directory)..state = 'disconnected';
    addTearDown(client.dispose);
    await client.importText(first);
  });

  for (final action in ['edit', 'rename', 'delete']) {
    test('queued $action rejects changed URI under the same id', () async {
      final original = client.profiles.single;
      final update = client.edit(0, next, original.name);
      final pending = switch (action) {
        'edit' => client.edit(0, stale, 'Stale'),
        'rename' => client.rename(0, 'Stale'),
        _ => client.remove(0),
      };
      await Future.wait([update, expectLater(pending, throwsFormatException)]);
      expect(client.profiles.single.id, original.id);
      expect(client.profiles.single.uri, next);
      expect(client.profiles.single.name, original.name);
    });
  }

  test('queued edit cannot undo a new name', () async {
    final rename = client.rename(0, 'Personal');
    final edit = client.edit(0, next, 'First');
    await Future.wait([rename, expectLater(edit, throwsFormatException)]);
    expect(client.profiles.single.name, 'Personal');
    expect(client.profiles.single.uri, first);
  });

  test('queued edit retains a new favorite', () async {
    await Future.wait([
      client.toggleFavorite(0),
      client.edit(0, next, 'First'),
    ]);
    expect(client.profiles.single.favorite, isTrue);
    expect(client.profiles.single.uri, next);
  });

  test('queued edit checks whether the server became active', () async {
    final edit = client.edit(0, next, 'First');
    client.state = 'running';
    await expectLater(edit, throwsFormatException);
    expect(client.profiles.single.uri, first);
  });
}
