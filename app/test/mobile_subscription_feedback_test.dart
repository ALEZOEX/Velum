import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:velum/client.dart';
import 'package:velum/mobile_servers.dart';

class _Client extends VelumClient {
  _Client()
    : super.android(
        directory: Directory('unused'),
        request: (_, _) => fail('Unexpected platform call'),
      );

  String failure = '';

  @override
  Future<void> updateSubscription(String id) async {
    if (failure.isNotEmpty) {
      subscriptions[0] = subscriptions.single.copyWith(error: failure);
      notifyListeners();
      throw FormatException(failure);
    }
    subscriptions[0] = subscriptions.single.copyWith(
      lastUpdated: DateTime.utc(2026),
      importFormat: SubscriptionFormat.xray,
      importSummary: 'Импортировано 2 из 3. Пропущено дублей 1.',
    );
    notifyListeners();
  }
}

void main() {
  testWidgets('failed refresh explains which list is still available', (
    tester,
  ) async {
    final client = _Client();
    addTearDown(client.dispose);
    client.subscriptions.add(
      const Subscription(
        id: 'a',
        title: 'Север',
        url: 'https://provider.invalid/private-token',
      ),
    );
    client.profiles.add(
      const Profile(
        'socks5://fixture.invalid:1080',
        'One',
        subscriptionId: 'a',
      ),
    );
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: ListenableBuilder(
            listenable: client,
            builder: (_, _) => MobileSubscriptions(
              client: client,
              onImport: () => fail('Unexpected import'),
            ),
          ),
        ),
      ),
    );
    for (final (error, reason) in [
      ('Сервер вернул пустой ответ подписки.', 'пустой ответ'),
      ('Сервер вернул неполный ответ подписки.', 'неполный ответ'),
      ('Подписка вернула HTTP 204.', 'HTTP 204'),
      ('Подписка вернула HTTP 304. private-token', 'HTTP 304'),
      (
        'Импорт отменён. Некорректная запись 3 из 188. private-token',
        '3 из 188',
      ),
    ]) {
      client.failure = error;
      await tester.tap(find.text('Обновить'));
      await tester.pumpAndSettle();
      expect(find.textContaining(reason), findsNWidgets(2));
      expect(find.textContaining('Прежний список сохранён.'), findsNWidgets(2));
      expect(find.textContaining('private-'), findsNothing);
      await tester.pump(const Duration(seconds: 5));
      await tester.pumpAndSettle();
    }
    client.profiles.clear();
    client.failure = 'private-token';
    await tester.tap(find.text('Обновить'));
    await tester.pumpAndSettle();
    expect(find.textContaining('Прежний список сохранён.'), findsNothing);
    expect(find.textContaining('private-'), findsNothing);
  });

  testWidgets('refresh distinguishes response entries from imported servers', (
    tester,
  ) async {
    final client = _Client();
    addTearDown(client.dispose);
    client.subscriptions.add(
      const Subscription(
        id: 'a',
        title: 'Север',
        url: 'https://provider.invalid/private-token',
        userAgent: 'private-agent',
        importSummary: 'Импортировано 2 из 2. Пропущено дублей 0.',
        importFormat: SubscriptionFormat.links,
      ),
    );
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: ListenableBuilder(
            listenable: client,
            builder: (_, _) => MobileSubscriptions(
              client: client,
              onImport: () => fail('Unexpected import'),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('Формат ответа · Ссылки'), findsOneWidget);
    expect(find.textContaining('в ответе провайдера · 2'), findsOneWidget);
    expect(find.textContaining('на этом устройстве'), findsOneWidget);
    expect(find.textContaining('в настройках подписки'), findsOneWidget);
    await tester.tap(find.text('Обновить'));
    await tester.pumpAndSettle();
    expect(find.text('Формат ответа · JSON Xray'), findsOneWidget);
    expect(find.textContaining('в ответе провайдера · 2'), findsNothing);
    const result =
        'Распознано записей в ответе провайдера · 3\n'
        'Импортировано 2. Пропущено дублей 1.';
    expect(find.text(result), findsOneWidget);
    expect(find.text('Подписка обновлена. JSON Xray\n$result'), findsOneWidget);
    expect(find.textContaining('private-'), findsNothing);
  });
}
