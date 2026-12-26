import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:velum/client.dart';
import 'package:velum/mobile_servers.dart';

void main() {
  for (final size in [const Size(320, 568), const Size(800, 1280)]) {
    testWidgets('large text keeps source search reset reachable at $size', (
      tester,
    ) async {
      await tester.binding.setSurfaceSize(size);
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final client = VelumClient.android(
        directory: Directory('unused'),
        request: (_, _) => fail('Unexpected platform call'),
      );
      addTearDown(client.dispose);
      client.subscriptions.addAll(const [
        Subscription(id: 'a', title: 'Север', url: 'https://a.invalid'),
        Subscription(id: 'b', title: 'Север', url: 'https://b.invalid'),
      ]);
      for (var i = 0; i < 189; i++) {
        client.profiles.add(
          Profile(
            'socks5://192.0.2.1:1080',
            'Node ${i.toString().padLeft(3, '0')}',
            id: 'node-$i',
            subscriptionId: i == 0 ? 'b' : 'a',
          ),
        );
      }
      await tester.pumpWidget(
        MaterialApp(
          builder: (context, child) => MediaQuery(
            data: MediaQuery.of(context)
                .copyWith(textScaler: const TextScaler.linear(1.5)),
            child: child!,
          ),
          home: Scaffold(
            body: MobileSubscriptions(
              client: client,
              onImport: () => fail('Unexpected import'),
              onSelected: () => fail('Unexpected selection'),
            ),
          ),
        ),
      );
      final open = find.text('Серверы · 188');
      await tester.ensureVisible(open);
      await tester.pumpAndSettle();
      await tester.tap(open.hitTestable());
      await tester.pumpAndSettle();

      final all = find.textContaining('Профилей 188 из 189');
      expect(find.textContaining(RegExp(r"TCP-адресов 1$")), findsOneWidget);
      expect(all, findsOneWidget);
      final search = find.byType(TextField);
      await tester.enterText(search, 'Node 188');
      await tester.pumpAndSettle();
      expect(find.textContaining('Профилей 1 из 189'), findsOneWidget);
      final reset = find.text('Все серверы этой подписки');
      await tester.ensureVisible(reset);
      await tester.pumpAndSettle();
      await tester.tap(reset.hitTestable());
      await tester.pumpAndSettle();
      expect(tester.widget<TextField>(search).controller!.text, isEmpty);
      expect(all, findsOneWidget);
      expect(reset, findsNothing);
    });
  }
}
