import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:velum/arena_servers.dart';
import 'package:velum/client.dart';
import 'package:velum/imports.dart';

class _LookupClient extends VelumClient {
  final activations = <int>[];

  @override
  Future<void> activateProfile(int index) async {
    activations.add(index);
    selected = index;
    notifyListeners();
  }
}

void main() {
  final field = find.byType(TextField);
  late _LookupClient client;
  late List<int> inspected;

  setUp(() {
    client = _LookupClient();
    inspected = [];
  });
  tearDown(() => client.dispose());

  Future<void> mount(WidgetTester tester) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          bottomNavigationBar: TextButton(
            autofocus: true,
            onPressed: () {},
            child: const Text('Dock'),
          ),
          body: ArenaServers(
            client: client,
            onImport: () {},
            onInspect: inspected.add,
            onSubscriptions: () {},
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  Future<void> search(WidgetTester tester, String query) async {
    await tester.enterText(field, query);
    await tester.pumpAndSettle();
  }

  Future<void> submit(WidgetTester tester) async {
    await tester.testTextInput.receiveAction(TextInputAction.search);
    await tester.pumpAndSettle();
  }

  testWidgets('188 equal names and endpoints stay distinct and build lazily', (
    tester,
  ) async {
    client.subscriptions.add(
      const Subscription(id: 's', url: 'https://example.test', title: 'Nodes'),
    );
    final links = List.generate(
      188,
      (i) =>
          'vless://synthetic@192.0.2.1:443?security=reality&type=splithttp&serverName=front$i.test#Same',
    );
    client.profiles.addAll(
      parseSubscriptionBody(links.join('\n'), subscriptionId: 's'),
    );
    await mount(tester);
    expect(find.text('188'), findsOneWidget);
    expect(find.text('Same').evaluate().length, inExclusiveRange(0, 188));
    expect(find.textContaining('front187.test'), findsNothing);

    await tester.tap(find.text('Nodes'));
    await tester.pumpAndSettle();
    expect(find.text('Same'), findsNothing);
    await search(tester, '  REALITY  Front187.test xHttp  ');
    expect(find.text('Same'), findsOneWidget);
    expect(find.textContaining('SNI: front187.test'), findsOneWidget);
    expect(find.text('Найдено 1 из 188'), findsOneWidget);
    await submit(tester);
    expect(client.activations, [187]);
    await tester.tap(find.byTooltip('Параметры сервера и QR'));
    expect(inspected, [187]);

    await tester.tap(find.byTooltip('Очистить поиск'));
    await tester.pumpAndSettle();
    expect(find.text('188'), findsOneWidget);
    expect(find.text('Same'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'Ctrl+F reaches the offscreen field, Escape clears and Enter requires a unique result',
    (tester) async {
      client.profiles.addAll(
        List.generate(
          40,
          (i) => parseProfile(
            'trojan://fake@192.0.2.1:443?sni=front$i.test#Node-$i',
          ),
        ),
      );
      await mount(tester);
      final scroll = tester
          .widget<CustomScrollView>(find.byType(CustomScrollView))
          .controller!;
      scroll.jumpTo(scroll.position.maxScrollExtent);
      await tester.pumpAndSettle();
      expect(find.text('Node-39'), findsOneWidget);
      expect(find.text('Node-0'), findsNothing);
      expect(Focus.of(tester.element(find.text('Dock'))).hasFocus, isTrue);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyF);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pumpAndSettle();
      expect(tester.widget<TextField>(field).focusNode!.hasFocus, isTrue);
      expect(field.hitTestable(), findsOneWidget);

      await search(tester, '192.0.2.1:443');
      await submit(tester);
      expect(client.activations, isEmpty);
      await search(tester, 'front39.test');
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      expect(tester.widget<TextField>(field).controller!.text, isEmpty);
      expect(find.text('Node-0'), findsOneWidget);
      expect(client.activations, isEmpty);
      expect(tester.takeException(), isNull);
    },
    variant: TargetPlatformVariant.only(TargetPlatform.linux),
  );

  testWidgets('row actions recheck the profile after a subscription refresh', (
    tester,
  ) async {
    client.profiles.addAll([
      parseProfile('trojan://fake@192.0.2.1:443#First'),
      parseProfile('trojan://fake@192.0.2.2:443#Second'),
    ]);
    await mount(tester);
    await search(tester, 'Second');
    // Simulate refresh after layout, before the next frame is built.
    client.profiles.removeAt(0);
    await tester.tap(find.byTooltip('Параметры сервера и QR'));
    expect(inspected, [0]);
    client.profiles.clear();
    await tester.tap(find.byTooltip('Параметры сервера и QR'));
    await tester.tap(find.textContaining('· TCP'));
    expect(inspected, [0]);
    expect(client.activations, isEmpty);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'searches transport and validated SNI without exposing unrelated URI fields',
    (tester) async {
      final vmess = base64.encode(
        utf8.encode(
          jsonEncode({
            'add': '192.0.2.1',
            'id': '00000000-0000-4000-8000-000000000001',
            'port': '443',
            'ps': 'Legacy',
            'sni': 'edge.test',
            'net': 'grpc',
            'tls': 'tls',
          }),
        ),
      );
      client.profiles.addAll([
        parseProfile('vmess://$vmess'),
        parseProfile('hy2://password@192.0.2.2:443?peer=udp.test#Quic'),
        parseProfile(
          'trojan://password@192.0.2.3:443?host=private.test&path=hidden&type=opaque&security=confidential&sni=bad%2Fname#Other',
        ),
        parseProfile('trojan://password@192.0.2.4:443?sni=%FF#Broken'),
      ]);
      await mount(tester);
      await search(tester, 'tls grpc edge.test');
      expect(find.text('Legacy'), findsOneWidget);
      await search(tester, 'udp hysteria2');
      expect(find.text('Quic'), findsOneWidget);
      for (final term in [
        'password',
        'private.test',
        'hidden',
        'opaque',
        'confidential',
        'bad/name',
      ]) {
        await search(tester, term);
        expect(find.text('Серверы не найдены'), findsOneWidget, reason: term);
      }
      await submit(tester);
      expect(client.activations, isEmpty);
      expect(tester.takeException(), isNull);
    },
  );
}
