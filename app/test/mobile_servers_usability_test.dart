import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:velum/arena_style.dart';
import 'package:velum/client.dart';
import 'package:velum/imports.dart';
import 'package:velum/mobile_probes.dart';
import 'package:velum/mobile_servers.dart';

class _Client extends VelumClient {
  _Client()
    : super.android(
        directory: Directory('unused'),
        request: (_, _) => throw StateError('Unexpected platform call'),
      ) {
    state = 'disconnected';
  }

  @override
  Future<void> activateProfile(int index) async {
    selected = index;
    notifyListeners();
  }
}

class _Socket extends Fake implements Socket {
  @override
  void destroy() {}
}

void main() {
  late _Client client;
  final calls = <String>[];
  final offline = <String>{};
  var selections = 0;

  Future<ConnectionTask<Socket>> connect(String host, int port) async {
    calls.add('$host:$port');
    if (offline.contains(host)) {
      throw const SocketException('private diagnostic');
    }
    return ConnectionTask.fromSocket(Future<Socket>.value(_Socket()), () {});
  }

  setUp(() {
    client = _Client();
    calls.clear();
    offline.clear();
    selections = 0;
  });
  tearDown(() => client.dispose());

  Future<void> mount(
    WidgetTester t, {
    bool quickPick = false,
    double scale = 1,
  }) async {
    t.view.physicalSize = const Size(320, 568);
    t.view.devicePixelRatio = 1;
    t.platformDispatcher.textScaleFactorTestValue = scale;
    addTearDown(t.view.reset);
    addTearDown(t.platformDispatcher.clearTextScaleFactorTestValue);
    await t.pumpWidget(
      MaterialApp(
        theme: arenaTheme(Brightness.dark),
        home: Scaffold(
          body: ListenableBuilder(
            listenable: client,
            builder: (_, _) => MobileServers(
              client: client,
              onSelected: () => selections++,
              onImport: () => fail('Unexpected import'),
              connect: connect,
              quickPick: quickPick,
            ),
          ),
        ),
      ),
    );
    await t.pumpAndSettle();
  }

  Future<void> tap(WidgetTester t, Finder finder) async {
    if (finder.hitTestable().evaluate().isEmpty) {
      await Scrollable.ensureVisible(t.element(finder), alignment: .5);
      await t.pumpAndSettle();
    }
    await t.tap(finder);
    await t.pumpAndSettle();
  }

  Future<void> search(WidgetTester t, String query) async {
    await t.enterText(find.byType(TextField), query);
    await t.pumpAndSettle();
  }

  Future<void> byLatency(WidgetTester t) async {
    await tap(t, find.byTooltip('Сортировка'));
    await tap(
      t,
      find.widgetWithText(CheckedPopupMenuItem<String>, 'По задержке TCP'),
    );
  }

  testWidgets(
    'TCP recommendation identifies the chosen alias among 188 namesakes',
    (t) async {
      client.profiles.add(parseProfile('hy2://fake@a.invalid:443#North'));
      for (var i = 1; i < 188; i++) {
        final host = i.isOdd ? 'a.invalid' : 'b.invalid';
        final type = i.isOdd ? 'xhttp' : 'tcp';
        client.profiles.add(
          parseProfile(
            'vless://synthetic@$host:443?security=tls&type=$type&sni=front$i.invalid#North',
          ),
        );
      }
      offline.add('b.invalid');
      await mount(t);
      await byLatency(t);
      await tap(t, find.text('Пинг TCP'));
      expect(calls, unorderedEquals(['a.invalid:443', 'b.invalid:443']));
      expect(find.text('Ответили 1  ·  Без ответа 1'), findsOneWidget);
      final pick = find.widgetWithText(OutlinedButton, 'Выбрать по пингу TCP');
      expect(
        find.descendant(of: pick, matching: find.text('VLESS · XHTTP · TLS')),
        findsOneWidget,
      );
      expect(
        find.descendant(of: pick, matching: find.text('SNI · front1.invalid')),
        findsOneWidget,
      );
      expect(client.selected, 0);
      await tap(t, pick);
      expect(client.selected, 1);
      expect(selections, 1);
      expect(calls, hasLength(2));
    },
  );

  testWidgets(
    '188 profiles on one endpoint can be selected by SNI and transport',
    (t) async {
      client.profiles.addAll(
        List.generate(
          188,
          (i) => parseProfile(
            'vless://synthetic@192.0.2.1:443?security=tls&type=xhttp&serverName=front$i.invalid#North',
            subscriptionId: 'fixture',
          ),
        ),
      );
      final original = client.profiles.toList();
      await mount(t, quickPick: true);
      final scroll = t
          .widget<CustomScrollView>(find.byType(CustomScrollView))
          .controller!;
      scroll.jumpTo(1600);
      await t.pumpAndSettle();
      expect(scroll.offset, greaterThan(0));
      await search(t, 'XHTTP');
      expect(scroll.offset, 0);
      await search(t, ' FRONT187.invalid   xHttp 192.0.2.1:443 ');
      expect(find.text('Профилей 1 из 188'), findsOneWidget);
      expect(find.text('SNI · front187.invalid'), findsOneWidget);
      await tap(t, find.byType(ListTile));
      expect(client.selected, 187);
      expect(selections, 1);
      expect(client.profiles, orderedEquals(original));
      expect(calls, isEmpty);
    },
  );

  testWidgets(
    'search excludes credentials and private fields, follows refreshed rows and resets filters',
    (t) async {
      client.profiles.add(
        parseProfile(
          'vless://secret-id@192.0.2.1:443?security=tls&type=xhttp&sni=front.invalid&host=hidden.invalid#North',
        ),
      );
      await mount(t, scale: 2);
      for (final term in ['secret-id', 'hidden.invalid']) {
        await search(t, term);
        expect(find.text('Ничего не найдено'), findsOneWidget);
        expect(find.byType(ListTile), findsNothing);
      }
      await search(t, 'front.invalid');
      expect(find.byType(ListTile), findsOneWidget);
      client.profiles[0] = client.profiles.first.copyWith(
        uri: 'trojan://synthetic@example.invalid:443?sni=changed.invalid',
      );
      client.notifyListeners();
      await t.pumpAndSettle();
      expect(find.text('Ничего не найдено'), findsOneWidget);
      await tap(t, find.text('Сбросить фильтры'));
      await tap(t, find.byTooltip('Только избранные'));
      expect(find.text('В избранном пока нет серверов'), findsOneWidget);
      await tap(t, find.text('Сбросить фильтры'));
      expect(find.text('SNI · changed.invalid'), findsOneWidget);
      expect(calls, isEmpty);
      expect(t.takeException(), isNull);
    },
  );

  testWidgets(
    'quick picker reuses successful TCP measurements without opening sockets',
    (t) async {
      client.profiles.addAll([
        parseProfile('socks5://a.invalid:1080#Alpha'),
        parseProfile('socks5://b.invalid:1080#Beta'),
        parseProfile('socks5://c.invalid:1080#Charlie'),
      ]);
      offline.add('a.invalid');
      final probes = MobileProbes(client, connect: connect);
      await probes.start(client.profiles.take(2));
      probes.dispose();
      expect(calls, hasLength(2));
      client.state = 'running';
      await mount(t, quickPick: true);
      await byLatency(t);
      expect(find.text('Пинг TCP'), findsNothing);
      expect(
        find.text('Ответили 1  ·  Без ответа 1  ·  Без замера 1'),
        findsOneWidget,
      );
      expect(
        (t.widget<ListTile>(find.byType(ListTile).first).title! as Text).data,
        'Beta',
      );
      await tap(t, find.text('Beta'));
      expect(client.selected, 1);
      expect(selections, 1);
      expect(calls, hasLength(2));
    },
  );

  testWidgets(
    'quick picker explains where to measure TCP when no results exist',
    (t) async {
      client.profiles.add(parseProfile('socks5://a.invalid:1080#Alpha'));
      await mount(t, quickPick: true);
      await byLatency(t);
      expect(
        find.textContaining('«Пинг TCP» на вкладке «Серверы»'),
        findsOneWidget,
      );
      expect(calls, isEmpty);
      expect(selections, 0);
    },
  );

  testWidgets(
    'retry is scoped to visible failed endpoints, excluding aliases, UDP and successes',
    (t) async {
      client.profiles.addAll([
        parseProfile('socks5://a.invalid:1080#GroupA'),
        parseProfile('socks5://b.invalid:1080#GroupB'),
        parseProfile('trojan://synthetic@b.invalid:1080#GroupAlias'),
        parseProfile('hy2://synthetic@b.invalid:443#GroupUDP'),
        parseProfile('socks5://c.invalid:1080#Other'),
      ]);
      offline.addAll(['b.invalid', 'c.invalid']);
      await mount(t, scale: 2);
      await tap(t, find.text('Пинг TCP'));
      expect(calls, hasLength(3));
      expect(find.text('Ответили 1  ·  Без ответа 2'), findsOneWidget);
      expect(find.textContaining('private diagnostic'), findsNothing);
      await search(t, 'Group');
      expect(find.text('Ответили 1  ·  Без ответа 1'), findsOneWidget);
      offline.clear();
      final retry = find.text('Повторить для адресов без ответа');
      await tap(t, retry);
      expect(calls.skip(3), ['b.invalid:1080']);
      expect(find.text('Ответили 2'), findsOneWidget);
      expect(retry, findsNothing);
      await tap(t, find.byTooltip('Очистить поиск'));
      expect(find.text('Ответили 2  ·  Без ответа 1'), findsOneWidget);
      client.state = 'running';
      client.notifyListeners();
      await t.pumpAndSettle();
      expect(retry, findsNothing);
      expect(t.takeException(), isNull);
    },
  );

  test(
    'equal TCP times and labels preserve the original order of SNI variants',
    () async {
      client.profiles.addAll(
        List.generate(
          188,
          (i) => parseProfile(
            'trojan://synthetic@a.invalid:443?sni=front$i.invalid#North',
          ),
        ),
      );
      final probes = MobileProbes(client, connect: connect);
      addTearDown(probes.dispose);
      await probes.start(client.profiles);
      final rows = client.profiles.toList();
      probes.sort(rows);
      expect(rows, orderedEquals(client.profiles));
      expect(calls, ['a.invalid:443']);
    },
  );
}
