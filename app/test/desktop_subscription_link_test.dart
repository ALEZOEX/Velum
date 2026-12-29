import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:velum/client.dart';
import 'package:velum/main.dart';

void main() {
  testWidgets('desktop exposes counts and a masked source in both menus', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(960, 640);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    const url = 'https://provider.invalid/secret';
    const source = Subscription(
      id: 'a',
      title: 'Source',
      url: url,
      fullXray: true,
      importFormat: SubscriptionFormat.xray,
      importSummary: 'Импортировано 1 из 2. Пропущено дублей 1.',
    );
    final client = VelumClient()
      ..state = 'disconnected'
      ..subscriptions.add(
        source.copyWith(fullXray: false, lastUpdated: DateTime.utc(2026)),
      )
      ..profiles.add(
        const Profile(
          'vless://test@192.0.2.1:443',
          'Server',
          id: '1',
          subscriptionId: 'a',
        ),
      );
    addTearDown(client.dispose);
    await tester.pumpWidget(VelumApp(client: client, initialize: false));
    await tester.pumpAndSettle();

    Future<void> tap(Finder finder) async {
      await tester.ensureVisible(finder);
      await tester.pumpAndSettle();
      await tester.tap(finder);
      await tester.pumpAndSettle();
    }

    expect(find.textContaining('Серверы · 1 ·'), findsOneWidget);
    await tap(find.text('Видны не все серверы?'));
    expect(
      tester
          .widget<ChoiceChip>(
            find.widgetWithText(ChoiceChip, 'Полный список Xray'),
          )
          .selected,
      isTrue,
    );
    await tap(find.text('Отмена'));
    expect(client.subscriptions.single.fullXray, isFalse);
    client.subscriptions[0] = source;
    client.notifyListeners();
    await tester.pumpAndSettle();
    final settings = find.byTooltip('Настройки подписки');
    final link = find.text('Ссылка подписки');
    final counts = find.textContaining(source.importSummary);
    await tap(settings);
    expect(counts, findsOneWidget);
    expect(find.textContaining('полный список Xray'), findsOneWidget);
    await tap(link);
    expect(find.text('Ссылка скрыта'), findsOneWidget);
    expect(find.text(url), findsNothing);
    await tap(find.text('Показать'));
    expect(find.text(url), findsOneWidget);
    await tap(find.text('Закрыть'));
    await tap(settings);
    await tap(find.text('Управление подпиской'));
    expect(counts, findsOneWidget);
    client.subscriptions[0] = source.copyWith(
      importSummary: url,
      error: 'Подписка вернула HTTP 403. $url?token=private',
    );
    client.notifyListeners();
    await tester.pumpAndSettle();
    expect(counts, findsNothing);
    expect(find.textContaining('HTTP 403'), findsOneWidget);
    expect(find.textContaining('token=private'), findsNothing);
    expect(find.textContaining('secret'), findsNothing);
    await tap(link);
    expect(find.text('Ссылка скрыта'), findsOneWidget);
    await tap(find.text('Изменить ссылку'));
    final field = find.byType(TextField);
    expect(tester.widget<TextField>(field).obscureText, isTrue);
    await tester.enterText(field, 'https://other.invalid/new-secret');
    await tester.pumpAndSettle();
    expect(find.text('Новый адрес — other.invalid'), findsOneWidget);
    await tap(find.text('Отмена'));
    expect(client.subscriptions.single.url, url);
    expect(find.textContaining('secret'), findsNothing);
  });
}
