import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:velum/arena_routing.dart';
import 'package:velum/client.dart';
import 'package:velum/route_catalog_page.dart';

void main() {
  const server = Profile('socks5://example.org:443', 'test', id: 'local');
  const picker = MethodChannel('app.velum/vpn');
  final sample = File('../docs/examples/routing/games-proxy-ru-direct.json')
      .readAsBytesSync();

  for (final action in ['Отмена', 'Открыть геобазы', 'catalog timeout']) {
    testWidgets('VPN becomes active during missing geo import: $action', (
      tester,
    ) async {
      final timeout = action == 'catalog timeout';
      final catalog = Completer<Map<String, dynamic>>();
      final requests = <String>[];
      final client = VelumClient.android(
        directory: Directory('unused'),
        request: (method, body) async {
          requests.add('$method $body');
          if (method == 'status') {
            return {
              'state': 'running',
              'activeProfile': server.fingerprint,
              'mode': 'tun',
            };
          }
          if (method != 'geodata' || body != null) {
            throw StateError('Unexpected command: $method');
          }
          if (timeout && requests.length == 2) return catalog.future;
          return {
            'entries': [
              for (final id in [
                'geoip:ru',
                'geosite:steam',
                'geosite:epicgames',
              ])
                {
                  'id': id,
                  'count': 1,
                  'size': 100,
                  'sha256': 'a' * 64,
                  'version': 'b' * 40,
                  'installed': false,
                },
            ],
          };
        },
      )..state = 'disconnected';
      addTearDown(client.dispose);
      client.profiles.add(server);
      client.settings['routeProfile'] = 'Existing';
      final before = jsonEncode(client.settings);
      final messenger = tester.binding.defaultBinaryMessenger;
      final calls = <String>[];
      messenger.setMockMethodCallHandler(picker, (call) async {
        calls.add(call.method);
        return sample;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(picker, null));

      Future<void> tap(Finder target) async {
        await tester.ensureVisible(target);
        await tester.pumpAndSettle();
        await tester.tap(target);
        await tester.pumpAndSettle();
      }

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: ArenaRouting(client: client, onBack: () {}),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tap(find.byTooltip('Действия с профилем'));
      await tap(find.text('Импорт из файла'));
      expect(find.textContaining('GeoIP · ru'), findsOneWidget);
      expect(find.textContaining('GeoSite · steam'), findsOneWidget);
      if (timeout) {
        await tester.tap(find.text('Открыть геобазы'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 400));
        expect(find.byType(RouteCatalogPage), findsOneWidget);
      }

      await client.refresh();
      await tester.pump();
      if (timeout) {
        catalog.complete({'error': 'timeout'});
        await tester.pumpAndSettle();
        expect(find.textContaining('Время ожидания геобаз'), findsOneWidget);
        expect(find.textContaining('Выбрать для импорта'), findsNothing);
        await tester.pageBack();
        await tester.pumpAndSettle();
      } else {
        await tap(find.text(action));
      }
      expect(find.byType(RouteCatalogPage), findsNothing);
      expect(find.text('Existing'), findsOneWidget);
      await tap(find.byTooltip('Действия с профилем'));
      final item = find.widgetWithText(
        PopupMenuItem<String>,
        'Импорт из файла',
      );
      expect(tester.widget<PopupMenuItem<String>>(item).enabled, isFalse);
      expect(calls, ['pickGeo']);
      expect(requests, [
        'geodata null',
        if (timeout) 'geodata null',
        'status null',
      ]);
      expect(client.running, isTrue);
      expect(client.activeProfile, server.fingerprint);
      expect(jsonEncode(client.settings), before);
    });
  }
}
