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
  testWidgets(
    'cancelled retry preserves partial results after a failed rescan',
    (tester) async {
      const files = {
        'geosite:first': '{"rules":[{"domain":["a.test"]}]}',
        'geosite:last': '{"rules":[{"domain":["b.test"]}]}',
      };
      final bundle = utf8.encode(jsonEncode(['velum-geo-v1', ...files.values]));
      const channel = MethodChannel('app.velum/vpn');
      final messenger = tester.binding.defaultBinaryMessenger;
      var cancel = false;
      messenger.setMockMethodCallHandler(channel, (call) async {
        expect(call.method, 'pickGeo');
        return cancel ? null : bundle;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));

      final installed = <String>{};
      final writes = <String>[];
      var failScan = false;
      final client = VelumClient.android(
        directory: Directory('unused'),
        request: (method, body) async {
          if (method == 'geodata/import') {
            final id = body!['id'] as String;
            writes.add(id);
            if (writes.length == 2) {
              failScan = true;
              return {'error': 'integrity'};
            }
            installed.add(id);
          } else {
            expect(method, 'geodata');
            if (failScan) {
              failScan = false;
              return {'error': 'cache'};
            }
          }
          return {
            'entries': files.entries.map((file) {
              final bytes = utf8.encode(file.value);
              final digest = sha256.convert(bytes).toString();
              return {
                'id': file.key,
                'size': bytes.length,
                'count': 1,
                'version': 'a' * 40,
                'sha256': digest,
                'installed': installed.contains(file.key),
                if (installed.contains(file.key)) ...{
                  'installedVersion': 'a' * 40,
                  'installedSha256': digest,
                } else if (writes.length >= 2)
                  'localError': 'integrity',
              };
            }).toList(),
          };
        },
      );
      addTearDown(client.dispose);
      await tester.pumpWidget(
        MaterialApp(
          home: const SizedBox.shrink(),
          initialRoute: '/catalog',
          routes: {'/catalog': (_) => RouteCatalogPage(client: client)},
        ),
      );
      await tester.pumpAndSettle();

      Future<void> preview() async {
        await tester.tap(find.byTooltip('Импорт геобаз из файла'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 400));
      }

      await preview();
      await tester.tap(find.text('Установить (2)'));
      await tester.pumpAndSettle();
      expect(installed, {'geosite:first'});
      expect(client.datasets, isEmpty);
      expect(find.textContaining('Обновите список геобаз'), findsOneWidget);

      cancel = true;
      await tester.tap(find.byTooltip('Импорт геобаз из файла'));
      await tester.pumpAndSettle();
      expect(
        find.text('Установка прервана. Установлено — 1 из 2.'),
        findsOneWidget,
      );
      expect(find.textContaining('Обновите список геобаз'), findsOneWidget);
      expect(
        find.textContaining(DatasetIssue.integrity.message),
        findsOneWidget,
      );
      cancel = false;
      await tester.tap(find.byTooltip('Обновить список'));
      await tester.pumpAndSettle();
      expect(client.datasets.last.issue, DatasetIssue.integrity);
      await preview();
      final confirm = tester.getCenter(find.text('Установить (1)'));
      // Two taps before the dialog's dismissal has painted a frame.
      await tester.tapAt(confirm);
      await tester.tapAt(confirm);
      await tester.pumpAndSettle();
      expect(find.byType(RouteCatalogPage), findsOneWidget);
      expect(writes, [...files.keys, 'geosite:last']);
      expect(client.datasets.every((entry) => entry.installed), isTrue);
      expect(find.text('Установлено из файла — 1 из 1.'), findsOneWidget);
    },
  );
}
