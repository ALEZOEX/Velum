import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:velum/arena_routing.dart';
import 'package:velum/client.dart';

void main() {
  final sample = File('../docs/examples/routing/games-proxy-ru-direct.json')
      .readAsStringSync();

  Future<void> tap(WidgetTester tester, Finder target) async {
    await tester.ensureVisible(target);
    await tester.pumpAndSettle();
    await tester.tap(target);
    await tester.pumpAndSettle();
  }

  Future<void> pick(
    WidgetTester tester,
    String text, {
    Set<String> installed = const {},
  }) async {
    final requests = <String>[];
    final client = VelumClient.android(
      directory: Directory('unused'),
      request: (method, body) async {
        requests.add('$method $body');
        return {
          'entries': [
            for (final id in [
              'geoip:ru',
              'geosite:steam',
              'geosite:epicgames',
              'geoip:de',
            ])
              {
                'id': id,
                'count': 1,
                'size': 100,
                'sha256': 'a' * 64,
                'version': 'b' * 40,
                'installed': installed.contains(id),
              },
          ],
        };
      },
    )..state = 'disconnected';
    final before = jsonEncode(client.settings);
    addTearDown(client.dispose);
    addTearDown(() {
      expect(requests, isNotEmpty);
      expect(requests, everyElement('geodata null'));
      expect(jsonEncode(client.settings), before);
    });
    const picker = MethodChannel('app.velum/vpn');
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(picker, (call) async {
      expect(call.method, 'pickGeo');
      return utf8.encode(text);
    });
    addTearDown(() => messenger.setMockMethodCallHandler(picker, null));
    tester.view.physicalSize = const Size(320, 568);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: ArenaRouting(client: client, onBack: () {}),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tap(tester, find.byTooltip('Действия с профилем'));
    await tap(tester, find.text('Импорт из файла'));
    expect(find.text('Имя нового профиля'), findsNothing);
  }

  testWidgets('Android offers the missing catalog entries without installing', (
    tester,
  ) async {
    await pick(tester, sample);
    for (final label in [
      'GeoIP · ru',
      'GeoSite · steam',
      'GeoSite · epicgames',
    ]) {
      expect(find.textContaining(label), findsOneWidget);
    }
    expect(find.textContaining('GeoIP · de'), findsNothing);
    expect(find.textContaining('Активный профиль не изменён'), findsOneWidget);
    expect(find.textContaining('Импорт геобаз из файла'), findsOneWidget);
    await tap(tester, find.text('Открыть геобазы'));
    expect(find.byTooltip('Импорт геобаз из файла'), findsOneWidget);
  });

  testWidgets('installed dependencies are omitted and cancel is safe', (
    tester,
  ) async {
    await pick(tester, sample, installed: {'geosite:steam', 'geoip:ru'});
    expect(find.textContaining('GeoSite · epicgames'), findsOneWidget);
    expect(find.textContaining('GeoSite · steam'), findsNothing);
    expect(find.textContaining('GeoIP · ru'), findsNothing);
    await tap(tester, find.text('Отмена'));
    expect(find.byTooltip('Действия с профилем'), findsOneWidget);
  });

  testWidgets('duplicate keys do not prompt installation', (tester) async {
    await pick(tester, sample.replaceFirst('"rules"', '"rules": [], "rules"'));
    expect(find.byType(SnackBar), findsOneWidget);
    expect(find.text('Открыть геобазы'), findsNothing);
  });

  testWidgets('unknown IDs stay private', (tester) async {
    await pick(tester, sample.replaceFirst('epicgames', 'private-id'));
    expect(find.byType(SnackBar), findsOneWidget);
    expect(find.textContaining('private-id'), findsNothing);
    expect(find.text('Открыть геобазы'), findsNothing);
  });
}
