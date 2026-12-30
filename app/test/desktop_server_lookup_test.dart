import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:velum/arena_connection.dart';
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

  for (final size in [const Size(510, 610), const Size(1200, 800)]) {
    testWidgets(
      'exact transport combines with group, protocol and search at $size',
      (tester) async {
        tester.view.physicalSize = size;
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.reset);
        client.subscriptions.add(
          const Subscription(
            id: 's',
            url: 'https://example.test',
            title: 'Nodes',
          ),
        );
        client.profiles.addAll([
          for (var i = 0; i < 185; i++)
            parseProfile('vless://test@node$i.invalid:443#North-XHTTP'),
          parseProfile('trojan://test@example.invalid:443?type=xhttp#North-T'),
          parseProfile('vless://test@example.invalid:443?type=xhttp#South'),
          parseProfile(
            'vless://test@a.invalid:443?type=splithttp#North-A',
            subscriptionId: 's',
          ),
        ]);
        await mount(tester);
        Future<void> tap(Finder target) async {
          await tester.tap(target);
          await tester.pumpAndSettle();
        }

        final menu = find.byTooltip('Фильтр по транспорту');
        await tap(find.text('Nodes'));
        await tap(menu);
        await tap(find.widgetWithText(CheckedPopupMenuItem<String>, 'XHTTP'));
        expect(
          tester.getSemantics(find.bySemanticsLabel('XHTTP')),
          isSemantics(isButton: true, label: 'XHTTP'),
        );
        expect(find.text('Найдено 3 из 188'), findsOneWidget);
        expect(find.text('North-XHTTP'), findsNothing);
        expect(find.text('North-A'), findsOneWidget);
        await tap(find.widgetWithText(ChoiceChip, 'VLESS'));
        expect(find.text('Найдено 2 из 188'), findsOneWidget);
        await search(tester, 'north');
        expect(find.text('Найдено 1 из 188'), findsOneWidget);
        expect(find.text('Мои серверы'), findsNothing);
        await submit(tester);
        expect(client.activations, [187]);
        await tap(menu);
        await tap(
          find.widgetWithText(CheckedPopupMenuItem<String>, 'Все транспорты'),
        );
        expect(find.text('Найдено 186 из 188'), findsOneWidget);
        await tap(find.byTooltip('Очистить поиск'));
        await tap(find.widgetWithText(ChoiceChip, 'Все'));
        expect(find.text('North-A'), findsNothing);
        expect(tester.takeException(), isNull);
      },
    );
  }

  testWidgets('home distinguishes redacted profiles from different sources', (
    tester,
  ) async {
    client.subscriptions.add(
      const Subscription(id: 's', title: 'Nodes', url: 'https://example.test'),
    );
    client.profiles.addAll([
      const Profile('vless://secretOne@one.test:443', 'secretOne', id: 'a'),
      const Profile('vless://secretTwo@two.test:443', 'secretTwo', id: 'b'),
      const Profile(
        'vless://secretThree@three.test:443',
        'secretThree',
        id: 'c',
        subscriptionId: 's',
      ),
    ]);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: ArenaConnection(
            client: client,
            onImport: () {},
            onInspect: inspected.add,
            onSubscriptions: () {},
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('№1 VLESS'), findsOneWidget);
    expect(find.text('№2 VLESS'), findsOneWidget);
    expect(find.textContaining('secret'), findsNothing);
    await tester.ensureVisible(find.text('№2 VLESS'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('№2 VLESS'));
    await tester.pumpAndSettle();
    expect(client.activations, [1]);
  });

  testWidgets('190 profiles retain exact source numbers after search and sort', (
    tester,
  ) async {
    client.profiles.addAll([
      for (var i = 1; i <= 190; i++)
        Profile(
          'vless://secret$i@192.0.2.$i:443?security=tls&type=xhttp&sni=front.test&path=/private$i',
          i == 2 ? 'Unique' : 'North',
          id: 'id$i',
          latencyMs: 191 - i,
        ),
    ]);
    await mount(tester);
    expect(find.text('Unique'), findsOneWidget);
    expect(find.text('№3 North'), findsOneWidget);
    await tester.tap(find.byTooltip('Сортировка · Исходный порядок'));
    await tester.pumpAndSettle();
    await tester.tap(
      find.widgetWithText(CheckedPopupMenuItem<String>, 'По задержке TCP'),
    );
    await tester.pumpAndSettle();
    await search(tester, '№18');
    expect(find.text('Найдено 1 из 190'), findsOneWidget);
    expect(find.text('№18 North'), findsOneWidget);
    await search(tester, 'North №188 XHTTP');
    expect(find.text('№188 North').hitTestable(), findsOneWidget);
    expect(find.text('Найдено 1 из 190'), findsOneWidget);
    for (final secret in ['secret188', '192.0.2.188', '/private188']) {
      expect(find.textContaining(secret), findsNothing);
      expect(
        find.bySemanticsLabel(RegExp(RegExp.escape(secret))),
        findsNothing,
      );
    }
    await tester.tap(find.byTooltip('Параметры сервера и QR'));
    expect(inspected, [187]);
    await search(tester, '№188');
    await submit(tester);
    expect(client.activations, [187]);
    expect(client.selected, 187);
    expect(tester.takeException(), isNull);
  });

  testWidgets('literal number signs in provider titles remain searchable', (
    tester,
  ) async {
    client.profiles.addAll([
      const Profile('socks5://192.0.2.1:8080', 'Berlin №7', id: 'a'),
      const Profile('socks5://192.0.2.2:8080', 'Paris', id: 'b'),
    ]);
    await mount(tester);
    await search(tester, 'berlin №7');
    expect(find.text('Berlin №7'), findsOneWidget);
    expect(find.text('Найдено 1 из 2'), findsOneWidget);
  });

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
    expect(
      find.textContaining(' Same').evaluate().length,
      inExclusiveRange(0, 188),
    );
    expect(find.textContaining('front187.test'), findsNothing);

    await tester.tap(find.text('Nodes'));
    await tester.pumpAndSettle();
    expect(find.text('№188 Same'), findsNothing);
    await search(tester, '  REALITY  Front187.test xHttp  ');
    expect(find.text('№188 Same'), findsOneWidget);
    expect(find.textContaining('SNI: front187.test'), findsOneWidget);
    expect(find.text('Найдено 1 из 188'), findsOneWidget);
    await submit(tester);
    expect(client.activations, [187]);
    await tester.tap(find.byTooltip('Параметры сервера и QR'));
    expect(inspected, [187]);

    await tester.tap(find.byTooltip('Очистить поиск'));
    await tester.pumpAndSettle();
    expect(find.text('188'), findsOneWidget);
    expect(find.text('№188 Same'), findsNothing);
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
