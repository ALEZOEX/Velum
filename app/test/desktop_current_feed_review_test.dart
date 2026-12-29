import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:velum/client.dart';
import 'package:velum/main.dart';
import 'package:velum/subscription_review.dart';

class _Client extends VelumClient {
  _Client({required super.directory});

  final previews = <Subscription>[];
  int saves = 0;
  int updates = 0;

  @override
  Future<SubscriptionReview> previewSubscription(
    Subscription source, {
    String? userAgent,
    bool? fullXray,
    bool resetSourceFormat = false,
  }) async {
    previews.add(source);
    return SubscriptionReview(
      current: 1,
      received: 2,
      imported: 2,
      withSni: 1,
      tcp: 2,
      xhttp: 0,
      format: SubscriptionFormat.encodedXray,
      userAgentChanged: false,
      onApply: () async {
        saves++;
      },
    );
  }

  @override
  Future<void> updateSubscription(String id) async {
    updates++;
  }
}

void main() {
  testWidgets(
    'review the current provider from its menu and cancel at 640px',
    (tester) => _review(tester, limited: false),
  );
  testWidgets(
    'older VLESS selections explain how to restore discovery',
    (tester) => _review(tester, limited: true),
  );
}

Future<void> _review(WidgetTester tester, {required bool limited}) async {
  tester.view.physicalSize = const Size(960, 640);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  final directory = Directory.systemTemp.createTempSync('velum-current-');
  addTearDown(() => directory.deleteSync(recursive: true));
  final source = limited
      ? const Subscription(
          id: 'b',
          title: 'B',
          url: 'https://b.test/feed',
          originalOnly: true,
          importFormat: SubscriptionFormat.encodedLinks,
        )
      : const Subscription(id: 'b', title: 'B', url: 'https://b.test');
  final client = _Client(directory: directory)
    ..subscriptions.addAll([
      const Subscription(id: 'a', title: 'A', url: 'http://a.test'),
      source,
    ])
    ..profiles.add(
      Profile(
        limited
            ? 'vless://00000000-0000-4000-8000-000000000001@192.0.2.1:443'
            : 'hy2://fake@192.0.2.1:443',
        'Test',
        id: '1',
        subscriptionId: 'b',
      ),
    );
  addTearDown(client.dispose);
  await tester.pumpWidget(VelumApp(client: client, initialize: false));
  await tester.pumpAndSettle();

  final settings = find.byTooltip('Настройки подписки');
  final review = find.text('Проверить ответ подписки');
  await tester.tap(settings);
  await tester.pumpAndSettle();
  expect(find.text('Управление подпиской'), findsOneWidget);
  expect(review, findsNothing);
  await tester.binding.handlePopRoute();
  await tester.pumpAndSettle();

  await tester.tap(find.text('B'));
  await tester.pumpAndSettle();
  await tester.tap(settings);
  await tester.pumpAndSettle();
  expect(
    find.textContaining('Автопоиск полного списка Xray выключен'),
    limited ? findsOneWidget : findsNothing,
  );
  expect(
    find.textContaining('«Автоматически»'),
    limited ? findsOneWidget : findsNothing,
  );
  expect(find.textContaining('Velum/0.2'), findsNothing);
  expect(review.hitTestable(), findsOneWidget);
  final action = find.widgetWithText(ListTile, 'Проверить ответ подписки');
  client.updatingSubscriptions.add(source.id);
  client.notifyListeners();
  await tester.pump();
  expect(tester.widget<ListTile>(action).enabled, isFalse);
  client.updatingSubscriptions.clear();
  client.notifyListeners();
  await tester.pumpAndSettle();
  await tester.tap(review);
  await tester.pumpAndSettle();
  expect(client.previews, isEmpty);
  expect(client.updates, 0);
  expect(client.saves, 0);
  await tester.tap(find.text('Проверить'));
  await tester.pumpAndSettle();
  expect(client.previews.single, same(source));
  expect(find.text('Сохранить'), findsOneWidget);
  await tester.ensureVisible(find.text('Отмена'));
  await tester.pumpAndSettle();
  await tester.tap(find.text('Отмена'));
  await tester.pumpAndSettle();
  expect(find.byType(Dialog), findsNothing);
  expect(settings.hitTestable(), findsOneWidget);
  expect(client.updates, 0);
  expect(client.saves, 0);
  expect(directory.listSync(), isEmpty);
}
