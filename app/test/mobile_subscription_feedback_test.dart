import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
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
  testWidgets('support copy omits private fields and separates stale counts', (
    tester,
  ) async {
    final client = _Client();
    addTearDown(client.dispose);
    final copies = <String>[];
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.setData') {
        copies.add(call.arguments['text'] as String);
      }
      return null;
    });
    addTearDown(
      () => messenger.setMockMethodCallHandler(SystemChannels.platform, null),
    );
    const sub = Subscription(
      id: 'private-id',
      title: 'Private Person',
      url: 'https://provider.invalid/private-token',
      userAgent: 'Bearer private-agent',
      error: 'Подписка вернула HTTP 403. private-response',
      importSummary: 'Импортировано 2 из 188. Пропущено дублей 186.',
      importFormat: SubscriptionFormat.encodedLinks,
      announceText: 'private-announcement',
    );
    client.subscriptions.add(sub);
    client.profiles.addAll([
      for (final name in ['private-one', 'private-two'])
        Profile('socks5://secret.invalid:1080', name, subscriptionId: sub.id),
      const Profile('socks5://manual.invalid:1080', 'Manual'),
    ]);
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
    final copy = find.text('Скопировать сводку без личных данных');
    final details = find.text('Как считается число серверов');
    await tester.ensureVisible(details);
    await tester.tap(details);
    await tester.pumpAndSettle();
    expect(find.textContaining('сбросьте поиск и фильтры'), findsOneWidget);
    expect(find.textContaining('уникальные пары'), findsOneWidget);
    await tester.tap(details);
    await tester.pumpAndSettle();
    await tester.ensureVisible(copy);
    await tester.pumpAndSettle();
    expect(copies, isEmpty);
    await tester.tap(copy);
    await tester.pumpAndSettle();
    expect(
      copies.single,
      [
        'Velum · Профилей без фильтров · 2',
        'Обновление не удалось. Сервер вернул HTTP 403. Прежний список сохранён.',
        'Последний успешный импорт · 2 из 188 распознанных записей. Дублей · 186',
        'Формат последнего импорта · Ссылки в Base64',
        'Нестандартный User-Agent сейчас · да',
      ].join('\n'),
    );

    for (final summary in [
      'Импортировано 2 из 2. Пропущено дублей 0.',
      'Импортировано 2 из 2. Пропущено дублей 0. private-token',
    ]) {
      client.subscriptions[0] = sub.copyWith(
        userAgent: 'Velum/0.2',
        error: 'private-error',
        importSummary: summary,
      );
      client.notifyListeners();
      await tester.pumpAndSettle();
      await tester.ensureVisible(copy);
      await tester.pumpAndSettle();
      await tester.tap(copy);
      await tester.pumpAndSettle();
      expect(copies.last, contains('Нестандартный User-Agent сейчас · нет'));
      expect(copies.last, isNot(contains('private')));
      expect(copies.last, isNot(contains('.invalid')));
    }
    expect(copies, hasLength(3));
    expect(copies[1], contains('2 из 2 распознанных записей'));
    expect(copies[2], contains('Нет данных о количестве'));

    final declined = sub.copyWith(
      error:
          'Обновление получило меньше серверов (2 вместо 188). '
          'Проверьте ответ подписки.',
      importSummary: 'Импортировано 188 из 188. Пропущено дублей 0.',
      declinedReply: const DeclinedReply(
        received: 188,
        imported: 2,
        format: SubscriptionFormat.xray,
      ),
    );
    client.subscriptions[0] = declined;
    client.notifyListeners();
    await tester.pumpAndSettle();
    const rejected =
        'Отклонённый ответ · JSON Xray\n'
        'Распознано 188 · Дубликаты 186 · К импорту 2';
    expect(find.text(rejected), findsOneWidget);
    await tester.ensureVisible(copy);
    await tester.pumpAndSettle();
    await tester.tap(copy);
    await tester.pumpAndSettle();
    expect(copies.last, contains(rejected));
    expect(copies.last, contains('Последний успешный импорт · 188 из 188'));
    expect(copies.last.toLowerCase(), isNot(contains('private')));
    expect(
      declined.copyWith(title: 'New').declinedReply,
      same(declined.declinedReply),
    );
    final otherRequest = declined.copyWith(userAgent: 'Other');
    expect(otherRequest.declinedReply, isNull);
    expect(otherRequest.error, isEmpty);
    expect(otherRequest.importSummary, declined.importSummary);
    expect(
      declined.copyWith(userAgent: declined.userAgent).error,
      declined.error,
    );
    expect(sub.copyWith(userAgent: 'Other').error, sub.error);
    expect(declined.copyWith(error: 'HTTP 403').declinedReply, isNull);
  });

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
    final details = find.text('Как считается число серверов');
    await tester.ensureVisible(details);
    await tester.tap(details);
    await tester.pumpAndSettle();
    expect(find.textContaining('на этом устройстве'), findsOneWidget);
    expect(find.textContaining('в настройках подписки'), findsOneWidget);
    await tester.tap(details);
    await tester.pumpAndSettle();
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
