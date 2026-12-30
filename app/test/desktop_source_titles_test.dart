import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:velum/client.dart';
import 'package:velum/main.dart';

class _LocalSources extends VelumClient {
  _LocalSources() {
    state = 'disconnected';
    for (final (id, title) in [
      ('a', 'https://feed.invalid/hidden-fixture'),
      ('b', 'token=hidden-fixture'),
    ]) {
      subscriptions.add(
        Subscription(id: id, title: title, url: 'https://$id.invalid'),
      );
      profiles.add(
        Profile(
          'socks://$id.invalid:1080',
          'Server $id',
          id: 'node-$id',
          subscriptionId: id,
        ),
      );
    }
  }

  (String, String?, int?)? saved;

  @override
  Future<void> configureSubscription(
    String id, {
    String? title,
    String? userAgent,
    bool? autoUpdate,
    int? intervalMinutes,
  }) async {
    saved = (id, title, intervalMinutes);
  }

  @override
  Future<void> updateSubscription(String id) async {
    final index = subscriptions.indexWhere((s) => s.id == id);
    subscriptions[index] = subscriptions[index].copyWith(
      lastUpdated: DateTime.utc(2026, 12, 1),
    );
    notifyListeners();
  }
}

void main() {
  Future<_LocalSources> mount(WidgetTester tester) async {
    tester.view.physicalSize = const Size(1100, 980);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final client = _LocalSources();
    addTearDown(client.dispose);
    await tester.pumpWidget(VelumApp(client: client, initialize: false));
    await tester.pumpAndSettle();
    return client;
  }

  Future<void> tap(WidgetTester tester, Finder target) async {
    await tester.tap(target);
    await tester.pumpAndSettle();
  }

  void checkTitles() {
    expect(
      find.textContaining('hidden-fixture', findRichText: true),
      findsNothing,
    );
    expect(find.text('№1 Подписка'), findsWidgets);
    expect(find.text('№2 Подписка'), findsWidgets);
  }

  Future<void> openSources(WidgetTester tester) async {
    await tap(tester, find.byKey(const ValueKey('nav-1')));
    await tap(tester, find.byTooltip('Настройки подписок').first);
  }

  testWidgets('private titles are numbered consistently on all desktop pages', (
    tester,
  ) async {
    await mount(tester);
    checkTitles();
    await tap(tester, find.text('№2 Подписка'));
    expect(find.text('Server b'), findsWidgets);
    checkTitles();
    await tap(tester, find.byKey(const ValueKey('nav-1')));
    checkTitles();
    await tap(tester, find.byTooltip('Настройки подписок').first);
    checkTitles();
  });

  testWidgets('refresh confirmation is scoped to the matching safe source', (
    tester,
  ) async {
    await mount(tester);
    await openSources(tester);
    await tap(tester, find.text('Обновить').last);
    final dialog = find.byType(AlertDialog);
    expect(
      find.descendant(of: dialog, matching: find.text('№2 Подписка')),
      findsOneWidget,
    );
    expect(find.textContaining('hidden-fixture'), findsNothing);
  });

  testWidgets(
    'changing the interval never reveals or overwrites a legacy title',
    (tester) async {
      final client = await mount(tester);
      await openSources(tester);
      await tap(tester, find.byTooltip('Настройки подписки').first);
      await tap(tester, find.text('Настройки подписки'));
      final fields = find.descendant(
        of: find.byType(AlertDialog),
        matching: find.byType(TextField),
      );
      expect(
        tester.widget<TextField>(fields.first).controller!.text,
        'Подписка',
      );
      await tester.enterText(fields.last, '120');
      await tap(tester, find.text('Сохранить'));
      expect(client.saved, ('a', null, 120));
    },
  );

  testWidgets(
    'rejects links as titles and keeps edits until the form is valid',
    (tester) async {
      final client = await mount(tester);
      await openSources(tester);
      await tap(tester, find.byTooltip('Настройки подписки').last);
      await tap(tester, find.text('Настройки подписки'));
      final fields = find.descendant(
        of: find.byType(AlertDialog),
        matching: find.byType(TextField),
      );
      await tester.enterText(fields.first, 'https://other.invalid/private');
      await tester.enterText(fields.last, '0');
      await tap(tester, find.text('Сохранить'));
      expect(client.saved, isNull);
      expect(find.textContaining('без ссылок и ключей'), findsOneWidget);
      expect(find.textContaining('10 080'), findsOneWidget);
      await tester.enterText(fields.first, 'North');
      await tester.enterText(fields.last, '180');
      await tap(tester, find.text('Сохранить'));
      expect(client.saved, ('b', 'North', 180));
      expect(tester.takeException(), isNull);
    },
  );
}
