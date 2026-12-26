import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:qr_flutter/qr_flutter.dart';
import 'package:velum/arena_style.dart';
import 'package:velum/client.dart';
import 'package:velum/mobile_routing.dart';
import 'package:velum/route_exchange.dart';
import 'package:velum/route_profiles.dart';

const _profile = RouteProfile('Тест', 'rules', [
  {'type': 'ip', 'action': 'block', 'value': '192.0.2.1'},
]);

Future<void> _tap(WidgetTester tester, Finder target) async {
  await tester.ensureVisible(target);
  await tester.pumpAndSettle();
  await tester.tap(target);
  await tester.pumpAndSettle();
}

void main() {
  for (final compact in [true, false]) {
    for (final (target, payload) in [
      ('Velum', _profile.export()),
      ('Happ', exportHapp(_profile)),
      ('INCY', exportIncy(_profile)),
    ]) {
      testWidgets('Android routing QR $target (compact $compact)', (
        tester,
      ) async {
        final binding = tester.binding;
        binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
        tester.view.physicalSize = const Size(320, 568);
        tester.view.devicePixelRatio = 1;
        tester.platformDispatcher.textScaleFactorTestValue = 2;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);
        addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
        final client = VelumClient.android(
          directory: Directory('unused'),
          request: (_, _) => throw StateError('Unexpected platform request'),
        )..state = 'disconnected';
        client.settings.addAll(RoutingProfiles(_profile, []).patch());
        final original = jsonEncode(client.settings);
        addTearDown(client.dispose);
        final messenger = binding.defaultBinaryMessenger;
        final copies = <MethodCall>[];
        messenger.setMockMethodCallHandler(SystemChannels.platform, (
          call,
        ) async {
          if (call.method == 'Clipboard.setData') copies.add(call);
          return null;
        });
        addTearDown(
          () =>
              messenger.setMockMethodCallHandler(SystemChannels.platform, null),
        );
        await tester.pumpWidget(
          MaterialApp(
            theme: arenaTheme(Brightness.dark),
            home: Scaffold(
              body: ListView(
                padding: const EdgeInsets.all(20),
                children: [MobileRouting(client: client, compact: compact)],
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        await _tap(
          tester,
          find.text(compact ? 'Маршрутизация' : 'Профили маршрутизации'),
        );
        await _tap(tester, find.byTooltip('Действия с профилем'));
        if (target == 'Velum') {
          await _tap(tester, find.text('Экспорт JSON'));
        } else {
          await _tap(tester, find.text('Экспорт в Happ / INCY'));
          await _tap(tester, find.text(target));
        }
        final preview = find.byWidgetPredicate(
          (widget) => widget is SelectableText && widget.data == payload,
          skipOffstage: false,
        );
        final qr = find.byType(QrImageView, skipOffstage: false);
        final reveal = find.text('Показать QR-код');
        expect(preview, findsOneWidget);
        expect(find.textContaining('отсканирует'), findsOneWidget);
        expect(qr, findsNothing);
        await _tap(tester, reveal);
        expect(
          find.bySemanticsLabel('QR-код маршрутизации для $target'),
          findsOneWidget,
        );
        expect(qr.hitTestable(), findsOneWidget);
        for (final state in [
          AppLifecycleState.inactive,
          AppLifecycleState.hidden,
          AppLifecycleState.paused,
          AppLifecycleState.hidden,
          AppLifecycleState.inactive,
        ]) {
          binding.handleAppLifecycleStateChanged(state);
          await tester.pump();
          expect(qr, findsNothing);
          expect(preview, findsNothing);
        }
        binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
        await tester.pumpAndSettle();
        expect(qr, findsNothing);
        await _tap(tester, reveal);
        expect(qr, findsOneWidget);
        await tester.tap(find.text('Закрыть'));
        await tester.pump();
        expect(qr, findsNothing);
        expect(preview, findsNothing);
        await tester.pumpAndSettle();
        expect(find.byTooltip('Действия с профилем'), findsOneWidget);
        expect(copies, isEmpty);
        expect(jsonEncode(client.settings), original);
      });
    }
  }
}
