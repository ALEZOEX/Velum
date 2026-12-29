import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:velum/client.dart';
import 'package:velum/main.dart';
import 'package:velum/subscription_review.dart';

class _Client extends VelumClient {
  _Client({required super.directory});

  final previews = <Subscription>[];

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
      onApply: () async => fail('Unexpected save'),
    );
  }

  @override
  Future<void> updateSubscription(String id) async => fail('Unexpected update');
}

void main() {
  testWidgets('desktop reviews only the chosen idle HTTPS source', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(360, 640);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    const source = Subscription(id: 'b', title: 'B', url: 'https://b.test');
    final directory = Directory.systemTemp.createTempSync('velum-review-');
    addTearDown(() => directory.deleteSync(recursive: true));
    final client = _Client(directory: directory)
      ..profiles.add(
        Profile(
          'hy2://fake@192.0.2.1:443',
          'Test',
          id: '1',
          subscriptionId: 'b',
        ),
      )
      ..subscriptions.addAll([
        const Subscription(id: 'a', title: 'A', url: 'https://a.test'),
        source,
        const Subscription(id: 'c', title: 'C', url: 'http://c.test'),
      ]);
    addTearDown(client.dispose);
    await tester.pumpWidget(VelumApp(client: client, initialize: false));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('nav-1')));
    await tester.pumpAndSettle();

    await tester.tap(find.byTooltip('Настройки подписок').first);
    await tester.pumpAndSettle();
    client.updatingSubscriptions.add('a');
    client.notifyListeners();
    await tester.pumpAndSettle();
    final review = find.ancestor(
      of: find.byTooltip('Проверить ответ подписки'),
      matching: find.byType(IconButton),
    );
    expect(review, findsNWidgets(2));
    expect(tester.widget<IconButton>(review.first).onPressed, isNull);
    await tester.ensureVisible(review.last);
    await tester.pumpAndSettle();
    await tester.tap(review.last);
    await tester.pumpAndSettle();
    expect(client.previews, isEmpty);
    await tester.ensureVisible(find.text('Проверить'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Проверить'));
    await tester.pumpAndSettle();
    expect(client.previews.single, same(source));
    expect(find.text('Сохранить'), findsOneWidget);
  });
}
