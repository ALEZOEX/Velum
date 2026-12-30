import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:velum/arena_style.dart';
import 'package:velum/client.dart';
import 'package:velum/mobile.dart';
import 'package:velum/mobile_servers.dart';

class _Client extends VelumClient {
  _Client()
    : super.android(
        directory: Directory('unused'),
        request: (_, _) => throw StateError('Unexpected platform call'),
      );

  final requests = <String>[];
  final responses = <Completer<bool>>[];

  @override
  Future<void> updateSubscription(String id) async {
    requests.add(id);
    final response = Completer<bool>();
    responses.add(response);
    updatingSubscriptions.add(id);
    notifyListeners();
    try {
      if (!await response.future) throw StateError('private-diagnostic');
      final index = subscriptions.indexWhere((s) => s.id == id);
      subscriptions[index] = subscriptions[index].copyWith(
        error: '',
        lastUpdated: DateTime.utc(2026, 12, 1),
      );
    } finally {
      updatingSubscriptions.remove(id);
      notifyListeners();
    }
  }
}

void main() {
  const north = Subscription(
    id: 'a',
    title: 'Север',
    url: 'https://provider.invalid/private-url',
    userAgent: 'Bearer private-agent',
    error: 'private-error',
  );
  const south = Subscription(
    id: 'b',
    title: 'Юг',
    url: 'https://other.invalid/private-id',
    error: 'Подписка вернула HTTP 403. private-response',
  );
  late _Client client;

  setUp(() => client = _Client()..state = 'disconnected');
  tearDown(() => client.dispose());

  Future<void> mount(WidgetTester t, List<Subscription> subscriptions) async {
    client.subscriptions.addAll(subscriptions);
    t.view.physicalSize = const Size(320, 568);
    t.view.devicePixelRatio = 1;
    t.platformDispatcher.textScaleFactorTestValue = 2;
    addTearDown(t.view.reset);
    addTearDown(t.platformDispatcher.clearTextScaleFactorTestValue);
    await t.pumpWidget(
      MaterialApp(
        theme: arenaTheme(Brightness.dark),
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
    await t.pumpAndSettle();
  }

  Future<void> search(WidgetTester t, String query) async {
    await t.enterText(find.byType(TextField), query);
    await t.pumpAndSettle();
  }

  testWidgets('summary and search use only displayed subscription names', (
    t,
  ) async {
    client.profiles.addAll(const [
      Profile('socks5://example.invalid:1080', 'Manual'),
      Profile('socks5://fixture.invalid:1080', 'One', subscriptionId: 'a'),
      Profile('socks5://fixture.invalid:1081', 'Two', subscriptionId: 'a'),
    ]);
    await mount(t, [
      north.copyWith(
        expires: DateTime.now().toUtc().subtract(const Duration(hours: 2)),
        upload: 100,
        download: 200,
        total: 1024,
      ),
      south.copyWith(title: 'Bearer private-title', error: ''),
    ]);
    expect(find.text('Подписок 2'), findsOneWidget);
    expect(find.text('Серверов 2'), findsOneWidget);
    expect(find.text('Ошибок 1'), findsOneWidget);
    expect(find.text('Истекло 1'), findsOneWidget);
    expect(find.text('Осталось 724 Б'), findsOneWidget);
    expect(find.textContaining('Срок истёк'), findsOneWidget);
    expect(find.textContaining('private-'), findsNothing);

    await t.drag(find.byType(CustomScrollView), const Offset(0, -350));
    await t.pumpAndSettle();
    expect(find.byType(TextField).hitTestable(), findsOneWidget);
    await search(t, '  сЕв  ');
    expect(find.text('Подписок 1 из 2').hitTestable(), findsOneWidget);
    expect(find.text('Север'), findsOneWidget);
    await search(t, 'private-');
    expect(find.text('Ничего не найдено'), findsOneWidget);
    await search(t, 'подпис');
    expect(find.text('Подписка'), findsOneWidget);
    expect(find.textContaining('private-'), findsNothing);
    expect(find.text('Серверов 0'), findsOneWidget);
    expect(find.textContaining('Повторить обновление'), findsNothing);
    await t.tap(find.byTooltip('Очистить поиск'));
    await t.pumpAndSettle();
    expect(find.text('Подписок 2'), findsOneWidget);
    expect(client.requests, isEmpty);
    expect(t.takeException(), isNull);
  });

  testWidgets('search accounts for hidden servers and failed updates', (
    t,
  ) async {
    client.profiles.addAll([
      for (var i = 0; i < 188; i++)
        Profile(
          'socks5://fixture.invalid:${1080 + i}',
          'Server $i',
          subscriptionId: i < 105 ? 'a' : 'b',
        ),
      const Profile('socks5://manual.invalid:1080', 'Manual'),
    ]);
    final original = client.profiles.toList();
    const timeout = 'Истекло время ожидания ответа подписки.';
    await mount(t, [
      north.copyWith(error: timeout, lastUpdated: DateTime.utc(2026, 12, 1)),
      south.copyWith(error: ''),
    ]);
    expect(find.text('Серверов 188'), findsOneWidget);
    expect(find.text('Серверы · 105'), findsOneWidget);
    expect(
      find.textContaining('$timeout Прежний список сохранён.'),
      findsOneWidget,
    );
    expect(
      find.textContaining('Последнее успешное обновление'),
      findsOneWidget,
    );

    await search(t, 'Юг');
    expect(find.text('Серверы · 83'), findsOneWidget);
    expect(
      find.text('Скрыто поиском · серверов 105, ошибок 1'),
      findsOneWidget,
    );
    expect(find.textContaining('Повторить обновление'), findsNothing);
    await search(t, 'нет');
    expect(find.text('Ничего не найдено'), findsOneWidget);
    expect(
      find.text('Скрыто поиском · серверов 188, ошибок 1'),
      findsOneWidget,
    );
    await t.tap(find.byTooltip('Очистить поиск'));
    await t.pumpAndSettle();
    expect(find.text('Серверов 188'), findsOneWidget);
    expect(find.textContaining('Скрыто поиском'), findsNothing);
    expect(client.profiles, orderedEquals(original));
    expect(client.requests, isEmpty);
    expect(t.takeException(), isNull);
  });

  testWidgets('invalid or overflowing counters never imply available quota', (
    t,
  ) async {
    const max = 0x7fffffffffffffff;
    expect(north.copyWith(upload: 0, download: 0).usedBytes, 0);
    expect(north.copyWith(upload: max - 1, download: 1).usedBytes, max);
    expect(north.copyWith(upload: 1).usedBytes, isNull);
    await mount(t, [north]);
    for (final (sent, received) in [(max, 1), (-1, 2), (2, -1), (-1, -1)]) {
      final sub = north.copyWith(upload: sent, download: received, total: 1024);
      expect(sub.usedBytes, isNull);
      client.subscriptions[0] = sub;
      client.notifyListeners();
      await t.pumpAndSettle();
      expect(find.byType(LinearProgressIndicator), findsNothing);
      expect(find.textContaining('Осталось'), findsNothing);
      expect(find.textContaining('· -'), findsNothing);
      expect(find.text('Лимит · 1 КБ'), findsOneWidget);
    }
  });

  testWidgets('partial counters and zero limits never imply available quota', (
    t,
  ) async {
    await mount(t, [
      north.copyWith(
        download: 128,
        total: 1024,
        expires: DateTime.now().toUtc().add(const Duration(hours: 4)),
      ),
      south.copyWith(upload: 1024, download: 0, total: 0),
    ]);
    expect(find.textContaining('Менее суток'), findsOneWidget);
    expect(find.text('Получено · 128 Б'), findsOneWidget);
    expect(find.text('Лимит · 1 КБ'), findsOneWidget);
    expect(find.textContaining('Осталось'), findsNothing);
    await search(t, 'Юг');
    await t.scrollUntilVisible(
      find.text('Использовано · 1 КБ'),
      180,
      scrollable: find.byType(Scrollable).first,
    );
    await t.pumpAndSettle();
    expect(find.text('Использовано · 1 КБ'), findsOneWidget);
    expect(find.text('Лимит исчерпан'), findsNothing);
    for (final total in [1024, 1023]) {
      client.subscriptions[1] = client.subscriptions[1].copyWith(total: total);
      client.notifyListeners();
      await t.pumpAndSettle();
      expect(find.text('Лимит исчерпан'), findsOneWidget);
      expect(find.textContaining('Осталось'), findsNothing);
      expect(
        t
            .widget<LinearProgressIndicator>(
              find.byType(LinearProgressIndicator),
            )
            .value,
        1,
      );
    }
    expect(client.requests, isEmpty);
    expect(t.takeException(), isNull);
  });

  testWidgets(
    'retry targets visible failures, skips busy rows and survives errors',
    (t) async {
      client.updatingSubscriptions.add('busy');
      await mount(t, [
        north,
        south.copyWith(title: 'Север-2'),
        for (final id in ['ok', 'busy', 'hidden', 'edit'])
          Subscription(
            id: id,
            title: id == 'hidden' ? 'Запад' : 'Север $id',
            url: 'https://example.invalid/$id',
            error: id == 'ok' ? '' : 'private-error',
          ),
      ]);
      await search(t, 'север');
      expect(client.requests, isEmpty);
      final retry = find.text('Повторить обновление (3)');
      await t.tap(retry);
      await t.tap(retry);
      await t.pumpAndSettle();
      expect(client.requests, ['a']);
      client.subscriptions.last = client.subscriptions.last.copyWith(
        title: 'Изменено',
      );
      client.responses.single.complete(false);
      await t.pumpAndSettle();
      expect(client.requests, ['a', 'b']);
      client.responses.last.complete(true);
      await t.pumpAndSettle();
      expect(find.text('Обновлено подписок · 1 из 3'), findsOneWidget);
      expect(client.requests, ['a', 'b']);
      expect(find.textContaining('private-'), findsNothing);
      expect(t.takeException(), isNull);
    },
  );

  testWidgets('refresh all is sequential and one tap starts one batch', (
    t,
  ) async {
    await mount(t, [north.copyWith(error: ''), south.copyWith(error: '')]);
    final all = find.text('Обновить все (2)');
    expect(
      t.getSize(find.widgetWithText(TextButton, 'Обновить все (2)')).height,
      greaterThanOrEqualTo(48),
    );
    await t.tap(all);
    await t.tap(all);
    await t.pumpAndSettle();
    expect(client.requests, ['a']);
    expect(find.text('Обновление · 1 из 2'), findsOneWidget);
    client.responses.single.complete(false);
    await t.pumpAndSettle();
    expect(client.requests, ['a', 'b']);
    expect(find.text('Обновление · 2 из 2'), findsOneWidget);
    client.responses.last.complete(true);
    await t.pumpAndSettle();
    expect(find.text('Обновлено подписок · 1 из 2'), findsOneWidget);
    expect(find.textContaining('private-'), findsNothing);
    expect(t.takeException(), isNull);
  });

  testWidgets('refresh search excludes hidden, busy, edited and new sources', (
    t,
  ) async {
    client.updatingSubscriptions.add('busy');
    await mount(t, [
      north.copyWith(error: ''),
      south,
      for (final id in ['busy', 'edited', 'ok'])
        Subscription(
          id: id,
          title: 'Север $id',
          url: 'https://example.invalid/$id',
        ),
    ]);
    await search(t, 'север');
    expect(find.textContaining('Обновить все'), findsNothing);
    await t.tap(find.text('Обновить найденные (3)'));
    await t.pumpAndSettle();
    expect(client.requests, ['a']);
    client.subscriptions[3] = client.subscriptions[3].copyWith(title: 'Другой');
    client.subscriptions.add(
      const Subscription(
        id: 'later',
        title: 'Север новый',
        url: 'https://example.invalid/late',
      ),
    );
    client.responses.single.complete(true);
    await t.pumpAndSettle();
    expect(client.requests, ['a', 'ok']);
    client.responses.last.complete(true);
    await t.pumpAndSettle();
    expect(find.text('Обновлено подписок · 2 из 3'), findsOneWidget);
    expect(t.takeException(), isNull);
  });

  testWidgets('a queued source cannot be replaced under the same id', (
    t,
  ) async {
    await mount(t, [
      north.copyWith(error: ''),
      south.copyWith(error: ''),
      const Subscription(id: 'gone', title: 'Запад', url: 'https://x.invalid'),
      const Subscription(id: 'ok', title: 'Восток', url: 'https://y.invalid'),
    ]);
    await t.tap(find.text('Обновить все (4)'));
    await t.pumpAndSettle();
    expect(client.requests, ['a']);
    client.subscriptions
      ..removeWhere((s) => s.id == 'gone' || s.id == 'b')
      ..add(south.copyWith(error: ''));
    client.responses.single.complete(true);
    await t.pumpAndSettle();
    expect(client.requests, ['a', 'ok']);
    client.responses.last.complete(true);
    await t.pumpAndSettle();
    expect(find.text('Обновлено подписок · 2 из 4'), findsOneWidget);
    expect(client.subscriptions.last.lastUpdated, isNull);
    expect(t.takeException(), isNull);
  });

  testWidgets('stopping a batch finishes only the active request', (t) async {
    await mount(t, [north.copyWith(error: ''), south.copyWith(error: '')]);
    await t.tap(find.text('Обновить все (2)'));
    await t.pumpAndSettle();
    await t.tap(find.text('Остановить после текущей'));
    await t.pumpAndSettle();
    expect(find.text('Завершаем текущую…'), findsOneWidget);
    expect(client.requests, ['a']);
    client.responses.single.complete(true);
    await t.pumpAndSettle();
    expect(client.requests, ['a']);
    expect(find.text('Остановлено · обновлено 1 из 2'), findsOneWidget);
    expect(find.text('Обновить все (2)'), findsOneWidget);
    expect(t.takeException(), isNull);
  });

  testWidgets('changing the search stops the remaining batch', (t) async {
    await mount(t, [north.copyWith(error: ''), south.copyWith(error: '')]);
    await t.tap(find.text('Обновить все (2)'));
    await t.pumpAndSettle();
    await search(t, 'север');
    expect(find.text('Завершаем текущую…'), findsOneWidget);
    client.responses.single.complete(true);
    await t.pumpAndSettle();
    expect(client.requests, ['a']);
    expect(find.text('Остановлено · обновлено 1 из 2'), findsOneWidget);
    expect(t.takeException(), isNull);
  });

  testWidgets('manual refresh skips non-HTTPS and already updating rows', (
    t,
  ) async {
    client.updatingSubscriptions.add('busy');
    await mount(t, [
      north.copyWith(error: ''),
      south.copyWith(error: ''),
      const Subscription(
        id: 'busy',
        title: 'В работе',
        url: 'https://busy.invalid',
      ),
      const Subscription(
        id: 'http',
        title: 'Локальная',
        url: 'http://example.invalid',
      ),
      const Subscription(
        id: 'auth',
        title: 'Другая',
        url: 'https://u:private-key@example.invalid',
      ),
    ]);
    expect(find.textContaining('Обновить все'), findsNothing);
    await t.tap(find.text('Обновить (2)'));
    await t.pumpAndSettle();
    client.updatingSubscriptions.add('b');
    client.responses.single.complete(true);
    await t.pumpAndSettle();
    expect(client.requests, ['a']);
    expect(find.text('Обновлено подписок · 1 из 2'), findsOneWidget);
    expect(find.textContaining('private-'), findsNothing);
    expect(t.takeException(), isNull);
  });

  testWidgets(
    'Opening a provider stops a batch behind the actual detail page',
    (t) async {
      client.subscriptions.addAll([
        north.copyWith(error: ''),
        south.copyWith(error: ''),
      ]);
      await t.pumpWidget(MobileApp(client: client));
      await t.pumpAndSettle();
      await t.tap(
        find.byWidgetPredicate(
          (w) => w is NavigationDestination && w.label == 'Подписки',
        ),
      );
      await t.pumpAndSettle();
      await t.tap(find.text('Обновить все (2)'));
      await t.pumpAndSettle();
      expect(client.requests, ['a']);
      final manage = find.byWidgetPredicate(
        (w) => w is Text && w.semanticsLabel == 'Управление · Юг',
      );
      await t.ensureVisible(manage);
      await t.pumpAndSettle();
      await t.tap(manage);
      await t.pumpAndSettle();
      expect(find.text('Подписка'), findsOneWidget);
      client.responses.single.complete(true);
      await t.pumpAndSettle();
      expect(client.requests, ['a']);
      await t.pageBack();
      await t.pumpAndSettle();
      expect(find.text('Обновить все (2)'), findsOneWidget);
      expect(client.requests, ['a']);
      expect(t.takeException(), isNull);
    },
  );

  testWidgets('an old queue cannot resume after opening and closing a source', (
    t,
  ) async {
    client.subscriptions.addAll([
      north.copyWith(error: ''),
      south.copyWith(error: ''),
      const Subscription(id: 'c', title: 'Восток', url: 'https://east.invalid'),
    ]);
    final scope = ValueNotifier<String?>(null);
    addTearDown(scope.dispose);
    await t.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: ListenableBuilder(
            listenable: Listenable.merge([client, scope]),
            builder: (_, _) => MobileSubscriptions(
              client: client,
              sourceId: scope.value,
              onImport: () => fail('Unexpected import'),
            ),
          ),
        ),
      ),
    );
    await t.tap(find.text('Обновить все (3)'));
    await t.pumpAndSettle();
    expect(client.requests, ['a']);
    scope.value = 'b';
    await t.pumpAndSettle();
    expect(find.text('Остановить после текущей'), findsNothing);
    scope.value = null;
    await t.pumpAndSettle();
    await t.tap(find.text('Обновить (2)'));
    await t.pumpAndSettle();
    expect(client.requests, ['a', 'b']);
    client.responses.first.complete(true);
    await t.pumpAndSettle();
    expect(client.requests, ['a', 'b']);
    expect(find.byType(SnackBar), findsNothing);
    expect(find.text('Остановить после текущей'), findsOneWidget);
    client.responses[1].complete(true);
    await t.pumpAndSettle();
    expect(client.requests, ['a', 'b', 'c']);
    client.responses[2].complete(true);
    await t.pumpAndSettle();
    expect(find.text('Обновлено подписок · 2 из 2'), findsOneWidget);
    expect(client.subscriptions.every((s) => s.lastUpdated != null), isTrue);
    expect(t.takeException(), isNull);
  });

  testWidgets('leaving the page stops pending retries', (t) async {
    await mount(t, [north, south]);
    await t.tap(find.text('Повторить обновление (2)'));
    await t.pumpWidget(const SizedBox.shrink());
    client.responses.single.complete(true);
    await t.pumpAndSettle();
    expect(client.requests, ['a']);
    expect(t.takeException(), isNull);
  });
}
