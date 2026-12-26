import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:velum/arena_servers.dart';
import 'package:velum/client.dart';

void main() {
  testWidgets('one click clears combined filters and keeps favorites', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(510, 610);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final client = VelumClient();
    addTearDown(client.dispose);
    client.profiles.addAll([
      for (var i = 0; i < 2; i++)
        Profile(
          'vless://test@node.invalid:443?type=xhttp&sni=front$i.invalid',
          'North $i',
          id: 'north$i',
          favorite: i == 0,
        ),
      const Profile('hy2://test@udp.invalid:443', 'UDP', id: 'udp'),
      const Profile('trojan://test@node.invalid:8443', 'North', id: 'other'),
      for (var i = 0; i < 184; i++)
        Profile('vless://test@node.invalid:443', 'South $i', id: 'south$i'),
    ]);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: ArenaServers(
            client: client,
            onImport: () {},
            onInspect: (_) {},
            onSubscriptions: () {},
          ),
        ),
      ),
    );
    Future<void> tap(Finder finder) async {
      await tester.tap(finder);
      await tester.pumpAndSettle();
    }

    final reset = find.text('Сбросить фильтры');
    final field = find.byType(TextField);
    final all = find.text('TCP · профилей 187 · адресов 2');
    expect(all, findsOneWidget);
    expect(reset, findsNothing);
    await tap(find.widgetWithText(ChoiceChip, 'VLESS'));
    await tap(find.byTooltip('Фильтр по транспорту'));
    await tap(find.widgetWithText(CheckedPopupMenuItem<String>, 'XHTTP'));
    await tester.enterText(field, 'North');
    await tester.pumpAndSettle();
    expect(find.text('Найдено 2 из 188'), findsOneWidget);
    expect(find.text('TCP · профилей 2 · адресов 1'), findsOneWidget);

    await tap(reset);
    expect(all, findsOneWidget);
    expect(tester.widget<TextField>(field).controller!.text, isEmpty);
    expect(tester.widget<TextField>(field).focusNode!.hasFocus, isTrue);
    expect(find.text('Транспорт'), findsOneWidget);
    await tap(find.text('Избранное'));
    expect(find.text('Найдено 1 из 188'), findsOneWidget);
    await tester.enterText(field, 'missing');
    await tester.pumpAndSettle();
    expect(find.text('Серверы не найдены'), findsOneWidget);
    await tap(reset);
    expect(all, findsOneWidget);
    expect(client.profiles.first.favorite, isTrue);
    await tester.enterText(field, 'North');
    await tester.pumpAndSettle();
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(reset, findsNothing);
  });
}
