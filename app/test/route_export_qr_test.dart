import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:qr_flutter/qr_flutter.dart';
import 'package:velum/arena_routing.dart';
import 'package:velum/client.dart';
import 'package:velum/route_exchange.dart';
import 'package:velum/route_profiles.dart';

const _profile = RouteProfile('Учебный', 'rules', [
  {'type': 'ip', 'action': 'block', 'value': '192.0.2.1'},
  {'type': 'cidr', 'action': 'proxy', 'value': '198.51.100.0/24'},
]);
const _feed = 'https://feed.example.org/rules?token=synthetic-secret';

void main() {
  late VelumClient client;
  final copies = <String>[];

  Future<void> tap(WidgetTester tester, Finder target) async {
    await tester.ensureVisible(target);
    await tester.pumpAndSettle();
    await tester.tap(target);
    await tester.pumpAndSettle();
  }

  Future<void> open(
    WidgetTester tester,
    String target,
    RouteProfile profile,
  ) async {
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    client = VelumClient(directory: Directory('unused'))
      ..state = 'disconnected'
      ..settings.addAll({
        ...RoutingProfiles(profile, []).patch(),
        'routeFeeds': {profile.name: _feed},
      });
    addTearDown(client.dispose);
    final messenger = tester.binding.defaultBinaryMessenger;
    copies.clear();
    messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.setData') {
        copies.add(call.arguments['text'] as String);
      }
      return null;
    });
    addTearDown(
      () => messenger.setMockMethodCallHandler(SystemChannels.platform, null),
    );
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: ArenaRouting(client: client, onBack: () {}),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tap(tester, find.byTooltip('Действия с профилем'));
    if (target == 'Velum') {
      await tap(tester, find.text('Экспорт JSON'));
    } else {
      await tap(tester, find.text('Экспорт в Happ / INCY'));
      await tap(tester, find.text(target));
    }
  }

  for (final (target, data) in [
    ('Velum', _profile.export()),
    ('Happ', exportHapp(_profile)),
    ('INCY', exportIncy(_profile)),
  ]) {
    testWidgets(
      '$target QR carries only the chosen rules, without applying them',
      (tester) async {
        await open(tester, target, _profile);
        final original = jsonEncode(client.settings);
        expect(find.byType(QrImageView), findsNothing);
        expect(find.textContaining('отсканирует'), findsOneWidget);
        final preview = find.byWidgetPredicate(
          (widget) => widget is SelectableText && widget.data == data,
          skipOffstage: false,
        );
        expect(preview, findsOneWidget);
        expect(data, isNot(contains('synthetic-secret')));
        if (target != 'Velum') {
          expect(find.textContaining('активировать'), findsOneWidget);
          expect(data, startsWith('${target.toLowerCase()}://routing/add/'));
        }
        expect(importRouting(data, android: true).toJson(), _profile.toJson());
        await tap(tester, find.text('Показать QR-код'));
        expect(
          find.bySemanticsLabel('QR-код маршрутизации для $target'),
          findsOneWidget,
        );
        final paint = tester.widget<CustomPaint>(
          find.descendant(
            of: find.byType(QrImageView),
            matching: find.byType(CustomPaint),
          ),
        );
        await tester.runAsync(() async {
          final image = await (paint.painter! as QrPainter).toImageData(384);
          final expected = await QrPainter(
            data: data,
            version: QrVersions.auto,
            gapless: true,
          ).toImageData(384);
          expect(image!.buffer.asUint8List(), expected!.buffer.asUint8List());
        });
        tester.binding.handleAppLifecycleStateChanged(
          AppLifecycleState.inactive,
        );
        await tester.pump();
        expect(find.byType(QrImageView, skipOffstage: false), findsNothing);
        expect(preview, findsNothing);
        tester.binding.handleAppLifecycleStateChanged(
          AppLifecycleState.resumed,
        );
        await tester.pumpAndSettle();
        expect(find.byType(QrImageView), findsNothing);
        await tap(tester, find.text('Показать QR-код'));
        await tap(tester, find.text('Закрыть'));
        expect(copies, isEmpty);
        expect(jsonEncode(client.settings), original);
      },
    );
  }

  testWidgets('losing focus before pointer up cancels route copying', (
    tester,
  ) async {
    await open(tester, 'Velum', _profile);
    final copy = find.text('Скопировать JSON');
    await tester.ensureVisible(copy);
    await tester.pumpAndSettle();
    final gesture = await tester.startGesture(tester.getCenter(copy));
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    await gesture.up();
    await tester.pumpAndSettle();
    expect(copies, isEmpty);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pumpAndSettle();
    await tap(tester, copy);
    expect(copies, [_profile.export()]);
  });

  testWidgets('a rejected INCY rule cannot reach the export dialog', (
    tester,
  ) async {
    await open(
      tester,
      'INCY',
      const RouteProfile('Проверка', 'rules', [
        {'type': 'domain', 'action': 'proxy', 'value': 'example.org'},
      ]),
    );
    expect(
      find.textContaining('Для INCY поддержаны только IPv4'),
      findsOneWidget,
    );
    expect(find.text('Показать QR-код'), findsNothing);
    expect(copies, isEmpty);
  });

  for (final bytes in [2953, 2954]) {
    testWidgets('Velum QR checks $bytes UTF-8 bytes before painting', (
      tester,
    ) async {
      final rules = List.generate(
        3,
        (i) => {
          'type': 'process',
          'action': 'proxy',
          'value': '$i${'я' * 430}',
        },
      );
      final profile = RouteProfile('Работа', 'rules', rules);
      rules.last['value'] =
          rules.last['value']! +
          'x' * (bytes - utf8.encode(profile.export()).length);
      final json = profile.export();
      expect(utf8.encode(json), hasLength(bytes));
      expect(json.length, lessThan(2953));
      expect(importRouting(json, android: false).toJson(), profile.toJson());
      await open(tester, 'Velum', profile);
      expect(find.textContaining('Android не поддерживает'), findsOneWidget);
      await tap(tester, find.text('Показать QR-код'));
      expect(tester.takeException(), isNull);
      expect(copies, isEmpty);
      if (bytes == 2953) {
        expect(find.byType(QrImageView), findsOneWidget);
      } else {
        expect(find.byType(QrImageView), findsNothing);
        expect(find.textContaining('слишком длинный'), findsOneWidget);
        await tap(tester, find.text('Скопировать JSON'));
        expect(copies, [json]);
      }
    });
  }
}
