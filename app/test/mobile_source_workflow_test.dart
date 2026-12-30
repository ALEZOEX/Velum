import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:velum/client.dart';
import 'package:velum/mobile.dart';

// Mirrors backup() in scripts/test-android-signed-subscription-apps.py.
Uint8List _backup() {
  const sources = {'games': 'VelumLab', 'control': 'VelumControl'};
  return utf8.encode(
    jsonEncode({
      'format': 'velum-backup',
      'version': 2,
      'selected': 0,
      'settings': {'dns': '192.0.2.53'},
      'profiles': [
        for (final entry in sources.entries)
          {
            'subscriptionId': entry.key,
            'uri': 'socks5://10.0.2.2:19080#${entry.value}',
          },
      ],
      'subscriptions': [
        for (final id in sources.keys)
          {
            'id': id,
            'title': id,
            'url': 'https://$id.invalid/lab',
            'autoUpdate': false,
            'suggestedRouting': {
              'name': 'Xray',
              'routeMode': 'rules',
              'rules': [
                for (final protocol in ['tcp', 'udp'])
                  {'type': 'protocol', 'value': protocol, 'action': 'proxy'},
              ],
            },
          },
      ],
    }),
  );
}

void main() {
  testWidgets(
    'restore, approve and persist Android scope for one subscription',
    (t) async {
      t.view.physicalSize = const Size(360, 640);
      t.view.devicePixelRatio = 1;
      addTearDown(t.view.resetPhysicalSize);
      addTearDown(t.view.resetDevicePixelRatio);
      final directory = (await t.runAsync(
        () => Directory.systemTemp.createTemp('velum-workflow-'),
      ))!;
      addTearDown(() => directory.delete(recursive: true));
      final identity = '10203:${base64Encode(List.filled(32, 9))}';
      const package = 'org.example.game';
      final messenger = t.binding.defaultBinaryMessenger;
      const vpn = MethodChannel('app.velum/vpn');
      const apps = MethodChannel('app.velum/apps');
      messenger.setMockMethodCallHandler(vpn, (call) async {
        expect(call.method, 'pickProfiles');
        return _backup();
      });
      messenger.setMockMethodCallHandler(apps, (call) async {
        expect(call.method, 'list');
        return {
          'apps': [
            {'name': package, 'label': 'Game', 'id': identity},
          ],
        };
      });
      addTearDown(() {
        messenger.setMockMethodCallHandler(vpn, null);
        messenger.setMockMethodCallHandler(apps, null);
      });

      VelumClient open() => VelumClient.android(
        directory: directory,
        request: (method, body) async => switch (method) {
          'status' => {'state': 'disconnected', 'mode': 'tun'},
          'forgetSource' => {'forgotten': true},
          'validateAppScope' => {'valid': true},
          _ => fail('Unexpected Android request: $method'),
        },
      )..state = 'disconnected';
      final client = open();
      addTearDown(client.dispose);

      Future<void> tap(Finder target) async {
        await Scrollable.ensureVisible(t.element(target), alignment: 0.5);
        await t.pumpAndSettle();
        expect(target.hitTestable(), findsOneWidget);
        await t.tap(target);
        await t.pumpAndSettle();
      }

      Future<void> tab(String label) => tap(
        find.byWidgetPredicate(
          (w) => w is NavigationDestination && w.label == label,
        ),
      );

      // The file flush and rename run on the host's clock. A fixed number of
      // simulated frames can finish well before a write on a busy runner.
      // Wait for the operation that owns the write, then settle navigation.
      Future<void> waitFor(Finder target) async {
        final elapsed = Stopwatch()..start();
        while (client.profileSelectionLocked || client.busy) {
          if (elapsed.elapsed > const Duration(seconds: 20)) {
            fail('The real storage operation did not finish before $target.');
          }
          await t.runAsync(() => Future<void>.delayed(Duration.zero));
          await t.pump();
        }
        await t.pumpAndSettle();
        expect(client.profileSelectionLocked || client.busy, isFalse);
        expect(target, findsWidgets);
      }

      final rules = find.text('Правила подписки');
      Future<void> review() async {
        await t.scrollUntilVisible(
          rules,
          150,
          scrollable: find
              .descendant(
                of: find.byType(CustomScrollView),
                matching: find.byType(Scrollable),
              )
              .first,
        );
        await tap(rules);
      }

      await t.pumpWidget(MobileApp(client: client));
      await t.pumpAndSettle();
      await tab('Настройки');
      await tap(find.text('Резервная копия'));
      await tap(find.text('Восстановить из файла'));
      await tap(find.text('Восстановить'));
      await waitFor(find.text('Резервная копия восстановлена'));
      expect(client.profiles[client.selected].subscriptionId, 'games');
      expect(client.subscriptions.map((s) => s.id), ['games', 'control']);
      expect(
        client.subscriptions.every(
          (s) => s.approvedRouting == null && !s.androidApps.custom,
        ),
        isTrue,
      );
      final control = client.subscriptions.last;
      await t.pageBack();
      await t.pumpAndSettle();
      await tab('Подписки');
      await tap(
        find.byWidgetPredicate(
          (w) => w is Text && w.semanticsLabel == 'Управление · games',
        ),
      );
      expect(find.text('Подписка'), findsOneWidget);
      await review();
      await tap(find.text('Принять правила'));
      await waitFor(find.textContaining('Сохранены правила подписки'));
      expect(client.subscriptions.first.approvedRouting, isNotNull);

      for (final (label, mode, summary) in [
        ('Напрямую', 'except', 'Напрямую · вне VPN 1'),
        ('Выбранные', 'only', 'Выбранные · через VPN 1'),
      ]) {
        await review();
        await tap(find.text('Приложения для этой подписки'));
        await tap(find.byType(DropdownButtonFormField<String>));
        await tap(find.text(label).last);
        final row = find.byKey(const ValueKey(package));
        await t.scrollUntilVisible(
          row,
          150,
          scrollable: find
              .descendant(
                of: find.byType(CustomScrollView),
                matching: find.byType(Scrollable),
              )
              .first,
        );
        await tap(find.text(package));
        await tap(find.text('Сохранить'));
        expect(
          client.subscriptions.first.androidApps.mode,
          mode == 'except' ? 'all' : 'except',
        );
        await tap(find.text('Согласен, применить'));
        await waitFor(find.textContaining(summary));
        expect(
          client.subscriptions.last.toJson(local: true),
          control.toJson(local: true),
        );
        expect(client.state, 'disconnected');
        await t.runAsync(() async {
          final reader = open();
          try {
            await reader.initialize();
            final first = reader.subscriptions.first;
            expect(first.id, 'games');
            expect(first.approvedRouting, isNotNull);
            expect(first.androidApps.mode, mode);
            expect(first.androidApps.identities, {package: identity});
            final second = reader.subscriptions.last;
            expect(second.id, 'control');
            expect(second.approvedRouting, isNull);
            expect(second.androidApps.custom, isFalse);
            expect(second.toJson(local: true), control.toJson(local: true));
          } finally {
            await reader.shutdown();
            reader.dispose();
          }
        });
      }
      await t.pumpWidget(const SizedBox.shrink());
    },
  );
}
