import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:velum/client.dart';
import 'package:velum/main.dart';

class _RejectedBackup extends VelumClient {
  _RejectedBackup({required super.directory});

  @override
  String exportBackup() => throw const FormatException('Test export rejected');
}

void main() {
  test(
    'backup fits the restore limit in UTF-8 bytes or fails at export',
    () async {
      const limit = 4 * 1024 * 1024;
      final dir = await Directory.systemTemp.createTemp('velum-backup-size-');
      addTearDown(() => dir.delete(recursive: true));
      final source = VelumClient(directory: dir);
      addTearDown(source.dispose);
      final target = VelumClient(directory: Directory('${dir.path}/restored'));
      addTearDown(target.dispose);

      // Keep each URI below 16 KiB, leaving room to adjust the last few bytes
      // of the compact backup through the ordinary exclusions editor.
      for (var i = 0; i < 256; i++) {
        final uri = 'trojan://synthetic@192.0.2.1:443#Node-$i'.padRight(
          16215,
          'x',
        );
        source.profiles.add(
          Profile(uri, 'Node-$i', id: 'test-$i', customName: true),
        );
      }
      await source.saveExclusions('');
      final store = File('${dir.path}/profiles.json');
      final saved =
          jsonDecode(await store.readAsString()) as Map<String, dynamic>;
      final compact = jsonEncode({'format': 'velum-backup', ...saved});
      final remaining = limit - utf8.encode(compact).length;
      final exclusions = 'я'.padRight(remaining - 1, 'x');
      await source.saveExclusions(exclusions);

      final backup = source.exportBackup();
      expect(utf8.encode(backup).length, limit);
      await target.restoreBackup(backup);
      expect(target.exclusions, exclusions);
      expect(target.profiles.length, source.profiles.length);
      final restored = File('${target.directory.path}/profiles.json');
      final persisted = jsonDecode(await restored.readAsString()) as Map;
      final profiles = persisted['profiles'] as List;
      expect(profiles.length, source.profiles.length);
      for (var i = 0; i < profiles.length; i++) {
        expect(profiles[i], source.profiles[i].toJson(), reason: 'profile $i');
      }
      await expectLater(
        target.restoreBackup('$backup '),
        throwsFormatException,
      );

      // The local store still fits because it has no backup format marker.
      await source.saveExclusions('$exclusions!');
      expect(await store.length(), lessThan(limit));
      expect(source.exportBackup, throwsFormatException);
    },
  );

  testWidgets('a failed export leaves the previous backup intact', (
    tester,
  ) async {
    final dir = Directory.systemTemp.createTempSync('velum-previous-backup-');
    addTearDown(() => dir.deleteSync(recursive: true));
    final previous = File('${dir.path}/backup.json')
      ..writeAsStringSync('previous');
    final client = _RejectedBackup(directory: dir);
    addTearDown(client.dispose);
    const channel = MethodChannel('plugins.flutter.io/file_selector');
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (
      call,
    ) async {
      expect(call.method, 'getSavePath');
      return previous.path;
    });
    await tester.pumpWidget(VelumApp(client: client, initialize: false));
    await tester.tap(find.byKey(const ValueKey('nav-5')));
    await tester.pumpAndSettle();
    for (final label in ['Дополнительные настройки', 'Экспортировать']) {
      final button = find.text(label);
      await tester.ensureVisible(button);
      await tester.pumpAndSettle();
      await tester.tap(button);
      await tester.pumpAndSettle();
    }
    expect(find.text('Test export rejected'), findsOneWidget);
    expect(previous.readAsStringSync(), 'previous');
  });
}
