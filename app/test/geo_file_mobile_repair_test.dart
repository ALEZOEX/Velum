import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:velum/client.dart';
import 'package:velum/route_catalog_page.dart';
import 'package:velum/route_dataset.dart';

void main() {
  for (final count in [4, 45]) {
    testWidgets('Android repairs one of $count local sets after cancellation', (
      tester,
    ) async {
      final files = {
        for (var i = 0; i < count; i++)
          'geosite:test$i': '{"rules":[{"domain":["host$i.test"]}]}\n',
      };
      const damaged = 'geosite:test1';
      final writes = <Map<String, dynamic>>[];
      final client = VelumClient.android(
        directory: Directory('unused'),
        request: (method, body) async {
          if (method == 'geodata/import') {
            writes.add(body!);
          } else {
            expect(method, 'geodata');
            expect(body, isNull);
          }
          return {
            'entries': files.entries.map((file) {
              final bytes = utf8.encode(file.value);
              final digest = sha256.convert(bytes).toString();
              final installed = file.key != damaged || writes.isNotEmpty;
              return {
                'id': file.key,
                'size': bytes.length,
                'count': 1,
                'version': 'a' * 40,
                'sha256': digest,
                'installed': installed,
                if (installed) ...{
                  'installedVersion': 'a' * 40,
                  'installedSha256': digest,
                } else
                  'localError': 'integrity',
              };
            }).toList(),
          };
        },
      );
      addTearDown(client.dispose);

      final bundle = jsonEncode(['velum-geo-v1', ...files.values]);
      // Same-size damage in an already installed member must block repair.
      final picks = [
        null,
        bundle.replaceFirst('host0', 'hostX'),
        bundle,
        bundle,
        bundle,
      ];
      const channel = MethodChannel('app.velum/vpn');
      final messenger = tester.binding.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(channel, (call) async {
        expect(call.method, 'pickGeo');
        final pick = picks.removeAt(0);
        return pick == null ? null : utf8.encode(pick);
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      tester.view.physicalSize = const Size(360, 640);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      await tester.pumpWidget(
        MaterialApp(home: RouteCatalogPage(client: client)),
      );
      await tester.pumpAndSettle();
      final pick = find.byTooltip('Импорт геобаз из файла');
      await tester.tap(pick);
      await tester.pumpAndSettle();
      expect(find.byType(AlertDialog), findsNothing);
      await tester.tap(pick);
      await tester.pumpAndSettle();
      expect(find.textContaining('Файл не совпадает'), findsOneWidget);

      for (final action in ['Отмена', 'Установить (1)']) {
        await tester.tap(pick);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 400));
        expect(
          find.textContaining('Уже установлено — ${count - 1}.'),
          findsOneWidget,
        );
        expect(client.datasets[1].issue, DatasetIssue.integrity);
        expect(writes, isEmpty);
        await tester.tap(find.text(action));
        await tester.pumpAndSettle();
      }
      expect(client.datasets.every((entry) => entry.installed), isTrue);
      await tester.tap(pick);
      await tester.pumpAndSettle();
      expect(find.text('Все наборы из файла уже установлены.'), findsOneWidget);
      expect(picks, isEmpty);
      expect(writes, [
        {'id': damaged, 'data': base64Encode(utf8.encode(files[damaged]!))},
      ]);
    });
  }
}
