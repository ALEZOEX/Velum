import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:velum/arena_servers.dart';
import 'package:velum/client.dart';
import 'package:velum/imports.dart';

void main() {
  testWidgets('desktop hides credentials in imported titles and search', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(510, 610);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final client = VelumClient();
    addTearDown(client.dispose);
    client.profiles.addAll([
      parseProfile('trojan://demo42@example.invalid:443#demo42'),
      parseProfile('trojan://demo42@example.invalid:443#token%3Ddemo42'),
      parseProfile('trojan://other@north.invalid:8443#North%20Bay'),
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
    expect(find.textContaining('demo42'), findsNothing);
    expect(find.text('North Bay'), findsOneWidget);

    Future<void> search(String query) async {
      await tester.enterText(find.byType(TextField), query);
      await tester.pumpAndSettle();
    }

    await search('demo42');
    expect(find.text('Серверы не найдены'), findsOneWidget);
    await search('example.invalid:443');
    expect(find.text('Найдено 2 из 3'), findsOneWidget);
    await search('Bay north.invalid:8443');
    expect(find.text('North Bay'), findsOneWidget);
  });
}
