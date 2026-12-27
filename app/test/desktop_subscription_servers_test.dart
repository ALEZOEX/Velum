import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:velum/arena_servers.dart';
import 'package:velum/client.dart';
import 'package:velum/main.dart';

void main() {
  test('server and subscription counts use the correct Russian form', () {
    expect(serverSummary(0, 0), '0 серверов · 0 подписок');
    expect(serverSummary(1, 1), '1 сервер · 1 подписка');
    expect(serverSummary(4, 2), '4 сервера · 2 подписки');
    expect(serverSummary(111, 14), '111 серверов · 14 подписок');
    expect(serverSummary(193, 21), '193 сервера · 21 подписка');
  });

  testWidgets('Show servers scopes filters to the chosen subscription ID', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1100, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final client = VelumClient();
    addTearDown(client.dispose);
    for (final id in ['north', 'south']) {
      client.subscriptions.add(
        Subscription(id: id, title: 'Nodes', url: 'https://$id.test'),
      );
      for (var i = 0; i < 188; i++) {
        final protocol = i.isEven ? 'vless' : 'trojan';
        client.profiles.add(
          Profile(
            '$protocol://test@node$i.invalid:443',
            '$id node $i',
            id: '$id-$i',
            subscriptionId: id,
            favorite: i == 0,
          ),
        );
      }
    }
    await tester.pumpWidget(VelumApp(client: client, initialize: false));
    await tester.pumpAndSettle();
    Future<void> tap(Finder finder) async {
      await tester.tap(finder);
      await tester.pumpAndSettle();
    }

    final servers = find.byKey(const ValueKey('nav-1'));
    final search = find.byType(TextField);
    final settings = find.byTooltip('Настройки подписок');
    final show = find.text('Показать серверы');
    await tap(servers);
    await tap(find.text('Избранное'));
    await tester.enterText(search, 'north');
    await tester.pumpAndSettle();
    expect(find.text('Найдено 1 из 376'), findsOneWidget);
    await tap(settings.first);
    expect(show, findsNWidgets(2));
    await tap(show.last);
    expect(find.text('Найдено 188 из 376'), findsOneWidget);
    expect(find.text('south node 0'), findsOneWidget);
    expect(find.text('north node 0'), findsNothing);
    expect(tester.widget<TextField>(search).controller!.text, isEmpty);

    await tap(find.widgetWithText(ChoiceChip, 'TROJAN'));
    expect(find.text('Найдено 94 из 376'), findsOneWidget);
    await tester.enterText(search, 'node 187');
    await tester.pumpAndSettle();
    expect(find.text('Найдено 1 из 376'), findsOneWidget);
    expect(find.text('south node 187'), findsOneWidget);
    await tap(settings);
    await tap(show.first);
    expect(find.text('Найдено 188 из 376'), findsOneWidget);
    expect(find.text('north node 0'), findsOneWidget);
    await tap(find.text('Избранное'));
    expect(find.text('Найдено 1 из 376'), findsOneWidget);
    await tap(find.text('Сбросить фильтры'));
    expect(find.text('376 серверов · 2 подписки'), findsOneWidget);

    await tap(settings.first);
    await tap(show.last);
    await tap(find.byKey(const ValueKey('nav-0')));
    await tap(servers);
    expect(find.text('376 серверов · 2 подписки'), findsOneWidget);
  });
}
