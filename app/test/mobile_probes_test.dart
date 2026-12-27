import 'dart:convert';
import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:velum/arena_style.dart';
import 'package:velum/client.dart';
import 'package:velum/imports.dart';
import 'package:velum/mobile_probes.dart';
import 'package:velum/mobile_profile_info.dart';
import 'package:velum/mobile_servers.dart';
import 'package:velum/wireguard.dart';

class _Socket extends Fake implements Socket {
  bool destroyed = false;
  @override
  void destroy() => destroyed = true;
}

class _Network {
  final calls = <(String, int)>[];
  final tasks = <Completer<Socket>>[];
  int cancelled = 0;
  bool finishAfterCancel = false;
  Future<ConnectionTask<Socket>> connect(String host, int port) async {
    calls.add((host, port));
    final request = Completer<Socket>();
    tasks.add(request);
    return ConnectionTask.fromSocket(request.future, () {
      cancelled++;
      if (finishAfterCancel) return;
      request.completeError(const SocketException('cancelled'));
    });
  }
}

void main() {
  late VelumClient client;
  late _Network network;
  setUp(() {
    network = _Network();
    client = VelumClient.android(
      directory: Directory('unused'),
      request: (_, _) => throw StateError('Unexpected platform request'),
    )..state = 'disconnected';
    client.profiles.addAll([
      parseProfile('trojan://synthetic@a.invalid:443#Alpha'),
      parseProfile('socks5://b.invalid:1080#Beta'),
      parseProfile('hy2://fake@a.invalid:443#Gamma'),
    ]);
    addTearDown(client.dispose);
  });

  Future<void> mount(WidgetTester tester, {double scale = 1}) async {
    tester.view.physicalSize = const Size(340, 800);
    tester.view.devicePixelRatio = 1;
    tester.platformDispatcher.textScaleFactorTestValue = scale;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    await tester.pumpWidget(
      MaterialApp(
        theme: arenaTheme(Brightness.dark),
        home: Scaffold(
          body: ListenableBuilder(
            listenable: client,
            builder: (_, _) => MobileServers(
              client: client,
              onSelected: () => fail('Selected a server'),
              onImport: () => fail('Opened import'),
              connect: network.connect,
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  Future<void> tap(WidgetTester tester, Finder finder) async {
    await tester.ensureVisible(finder);
    await tester.tap(finder);
    await tester.pumpAndSettle();
  }

  testWidgets(
    '188 labels on two endpoints show separate server and probe counts',
    (tester) async {
      client.profiles
        ..clear()
        ..addAll(
          List.generate(
            188,
            (i) => parseProfile(
              'trojan://synthetic@s${i % 2}.invalid:443#Server$i',
              subscriptionId: 'fixture',
            ),
          ),
        );
      await mount(tester);
      expect(find.text('Профилей 188  ·  TCP-адресов 2'), findsOneWidget);
      await tap(tester, find.text('Пинг TCP'));
      expect(network.calls.length, 2);
      await tap(tester, find.text('Стоп · 0/2'));
    },
  );

  for (final (count, byLatency) in [(188, false), (500, true)]) {
    testWidgets('TCP progress keeps $count filtered rows lazy and selected', (
      tester,
    ) async {
      client.profiles
        ..clear()
        ..addAll(
          List.generate(count, (i) {
            final id = (count - i).toString().padLeft(3, '0');
            return parseProfile('socks5://node$id.invalid:1080#Node$id');
          }),
        );
      client.selected = count - 1;
      await mount(tester);
      await tester.enterText(find.byType(TextField), 'NODE 1080');
      await tester.pumpAndSettle();
      if (byLatency) {
        await tap(tester, find.byTooltip('Сортировка'));
        await tap(
          tester,
          find.widgetWithText(CheckedPopupMenuItem<String>, 'По задержке TCP'),
        );
      }
      final tiles = find.byType(ListTile);
      expect(tiles.evaluate().length, inExclusiveRange(0, count));
      await tap(tester, find.text('Пинг TCP'));
      expect(network.calls.first, ('node001.invalid', 1080));
      expect(find.text('Проверка TCP…'), findsWidgets);

      var listBuilds = 0;
      var detailBuilds = 0;
      final previous = debugOnRebuildDirtyWidget;
      debugOnRebuildDirtyWidget = (element, builtOnce) {
        if (element.widget is MobileServers) listBuilds++;
        if (element.widget is MobileProfileInfo) detailBuilds++;
        previous?.call(element, builtOnce);
      };
      try {
        for (var i = 0; i < 12; i++) {
          if (i == 1) {
            network.tasks[i].complete(_Socket());
          } else {
            network.tasks[i].completeError(const SocketException('synthetic'));
          }
          await tester.pump(const Duration(milliseconds: 16));
          expect(find.text('Стоп · ${i + 1}/$count'), findsOneWidget);
        }
      } finally {
        debugOnRebuildDirtyWidget = previous;
      }
      expect((listBuilds, detailBuilds), (0, 0));
      expect(find.textContaining(' мс'), findsOneWidget);
      final selected = find.widgetWithText(ListTile, 'Node001');
      expect(tester.widget<ListTile>(selected).selected, isTrue);
      expect(tester.widget<ListTile>(tiles.first).selected, isTrue);

      // Changing the filter must still rebuild the list mid-batch.
      await tester.enterText(find.byType(TextField), 'Node001');
      await tester.pump();
      expect(tiles, findsOneWidget);
      expect(tester.widget<ListTile>(selected).selected, isTrue);
      expect(find.text('TCP · нет соединения'), findsOneWidget);
      await tester.enterText(find.byType(TextField), '');
      await tester.pump();
      await tap(tester, find.text('Стоп · 12/$count'));
      expect(tester.widget<ListTile>(selected).selected, isTrue);
      expect(client.selected, count - 1);
      expect(
        find.textContaining('Ответили 1  ·  Без ответа 11'),
        findsOneWidget,
      );
      if (byLatency) {
        expect(
          (tester.widget<ListTile>(tiles.first).title! as Text).data,
          'Node002',
        );
      }
    });
  }

  testWidgets('TCP action, progress, failure, sorting and UDP exclusion', (
    tester,
  ) async {
    await mount(tester);
    final original = client.profiles.toList();
    expect(network.calls, isEmpty);
    await tap(tester, find.byTooltip('Как измеряется пинг TCP'));
    expect(find.textContaining('не гарантирует работу VPN'), findsOneWidget);
    await tap(tester, find.text('Закрыть'));
    await tap(tester, find.text('Пинг TCP'));
    expect(network.calls, [('a.invalid', 443), ('b.invalid', 1080)]);
    expect(find.text('Стоп · 0/2'), findsOneWidget);
    expect(find.text('UDP · TCP не проверяется'), findsOneWidget);
    network.tasks.first.completeError(const SocketException('synthetic'));
    await tester.pumpAndSettle();
    expect(find.text('Стоп · 1/2'), findsOneWidget);
    expect(find.text('TCP · нет соединения'), findsOneWidget);
    final socket = _Socket();
    network.tasks.last.complete(socket);
    await tester.pumpAndSettle();
    expect(socket.destroyed, isTrue);
    expect(find.textContaining(' мс'), findsOneWidget);
    await tap(tester, find.byTooltip('Сортировка'));
    await tap(
      tester,
      find.widgetWithText(CheckedPopupMenuItem<String>, 'По задержке TCP'),
    );
    final first = tester.widget<ListTile>(find.byType(ListTile).first);
    expect((first.title! as Text).data, 'Beta');
    expect(client.profiles, orderedEquals(original));
    expect(client.selected, 0);
    expect(find.textContaining('synthetic'), findsNothing);
  });

  testWidgets('WireGuard never inherits a favorite TCP alias result', (tester) async {
    final payload = base64Url.encode(utf8.encode(
      '[Interface]\n[Peer]\nEndpoint = 192.0.2.1:443\n',
    )).replaceAll('=', '');
    client.profiles
      ..clear()
      ..addAll([
        storedWireGuard('wireguard://192.0.2.1:443/$payload').copyWith(favorite: true),
        parseProfile('socks5://192.0.2.1:443#Proxy'),
      ]);
    await mount(tester);
    await tap(tester, find.text('Пинг TCP'));
    expect(network.calls.single, ('192.0.2.1', 443));
    network.tasks.single.completeError(const SocketException('synthetic'));
    await tester.pumpAndSettle();
    expect(find.text('TCP · нет соединения'), findsOneWidget);
    await tap(tester, find.text('Пинг TCP'));
    network.tasks.last.complete(_Socket());
    await tester.pumpAndSettle();
    expect(find.widgetWithText(OutlinedButton, 'Proxy'), findsOneWidget);
    await tap(tester, find.byTooltip('Только избранные'));
    expect(find.text('UDP · TCP не проверяется'), findsOneWidget);
    expect(find.textContaining('Пинг TCP недоступен'), findsOneWidget);
    expect(find.text('Выбрать по пингу TCP'), findsNothing);
    expect(find.textContaining(' мс'), findsNothing);
    await tap(tester, find.byTooltip('Действия с сервером'));
    expect(find.text('Проверить TCP'), findsNothing);
    expect(network.calls, hasLength(2));
    expect(client.selected, 0);
  });

  testWidgets('filtered batch, individual check and stale menu', (
    tester,
  ) async {
    await mount(tester);
    await tester.enterText(find.byType(TextField), 'Beta');
    await tester.pumpAndSettle();
    await tap(tester, find.text('Пинг TCP'));
    expect(network.calls.single, ('b.invalid', 1080));
    await tap(tester, find.text('Стоп · 0/1'));
    expect(network.cancelled, 1);
    expect(find.text('TCP · нет соединения'), findsNothing);
    await tap(tester, find.byTooltip('Действия с сервером'));
    await tap(tester, find.text('Проверить TCP'));
    expect(network.calls.last, ('b.invalid', 1080));
    network.tasks.last.complete(_Socket());
    await tester.pumpAndSettle();
    await tap(tester, find.byTooltip('Действия с сервером'));
    client.profiles[1] = client.profiles[1].copyWith(
      uri: 'socks5://new.invalid:8080',
    );
    client.notifyListeners();
    await tester.pumpAndSettle();
    await tap(tester, find.text('Проверить TCP'));
    expect(network.calls, hasLength(2));
    expect(find.textContaining(' мс'), findsNothing);
  });

  testWidgets('VPN transitions and app background stop TCP attempts', (
    tester,
  ) async {
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await mount(tester, scale: 2);
    await tap(tester, find.text('Пинг TCP'));
    client
      ..state = 'running'
      ..notifyListeners();
    await tester.pumpAndSettle();
    expect(network.cancelled, 2);
    expect(find.textContaining('Отключите VPN'), findsOneWidget);
    await tap(tester, find.text('Пинг TCP'));
    expect(network.calls, hasLength(2));
    client
      ..state = 'disconnected'
      ..notifyListeners();
    await tester.pumpAndSettle();
    await tap(tester, find.text('Пинг TCP'));
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    await tester.pumpAndSettle();
    expect(network.cancelled, 4);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pumpAndSettle();
    expect(network.calls, hasLength(4));
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'refresh cancels a filtered batch even if an alias keeps the address',
    (tester) async {
      final rows = List.generate(
        188,
        (i) =>
            parseProfile('socks5://node$i.invalid:1080', subscriptionId: 'sub'),
      );
      final alias = parseProfile('http://node0.invalid:1080#Other');
      client.profiles
        ..clear()
        ..addAll([...rows, alias]);
      final probes = MobileProbes(client, connect: network.connect);
      addTearDown(probes.dispose);
      network.finishAfterCancel = true;
      final run = probes.start(rows);
      await tester.pump();
      expect(network.calls, hasLength(4));
      client.profiles[0] = rows.first.copyWith(
        uri: 'socks5://new.invalid:8080',
      );
      client.notifyListeners();
      await tester.pump();
      expect(probes.running, isFalse);
      final lateSocket = _Socket();
      network.tasks.first.complete(lateSocket);
      for (final task in network.tasks.skip(1)) {
        task.completeError(const SocketException('late failure'));
      }
      await tester.pump();
      await run;
      expect(lateSocket.destroyed, isTrue);
      expect(network.cancelled, 4);
      expect(network.calls, hasLength(4));
      expect(probes.label(alias), isNull);
      expect(probes.label(client.profiles.first), isNull);
    },
  );

  testWidgets(
    'refresh invalidates a finished row while another dial is pending',
    (tester) async {
      final probes = MobileProbes(client, connect: network.connect);
      addTearDown(probes.dispose);
      final run = probes.start(client.profiles);
      network.tasks.first.complete(_Socket());
      await tester.pump();
      expect(probes.completed, 1);
      final old = client.profiles.first;
      client.profiles[0] = old.copyWith(uri: 'socks5://new.invalid:8080');
      client.notifyListeners();
      await tester.pump();
      expect(probes.running, isFalse);
      await run;
      expect(network.cancelled, 1);
      expect(probes.label(old), isNull);
      expect(probes.label(client.profiles.first), isNull);
      expect(probes.best(client.profiles), isNull);
    },
  );

  testWidgets('replacement discards partial results across repeated taps', (
    tester,
  ) async {
    client.profiles
      ..clear()
      ..addAll(
        List.generate(500, (i) => parseProfile('socks5://node$i.invalid:1080')),
      );
    final probes = MobileProbes(client, connect: network.connect);
    addTearDown(probes.dispose);
    network.finishAfterCancel = true;
    final run = probes.start(client.profiles);
    network.tasks.first.complete(_Socket());
    await tester.pump();
    final visible = client.profiles.take(100).toList();
    probes.sort(visible);
    for (var i = 0; i < 100; i++) {
      await probes.start(visible);
    }
    expect(network.calls, hasLength(5));

    final replacement = parseProfile('http://node0.invalid:1080#Imported');
    client.profiles.removeAt(0);
    client.profiles.add(replacement);
    client.notifyListeners();
    await tester.pump();
    expect(probes.running, isFalse);
    expect(network.cancelled, 4);
    final next = probes.start([client.profiles.first]);
    for (final task in network.tasks.skip(1).take(4)) {
      task.completeError(const SocketException('late failure'));
    }
    await tester.pump();
    await run;
    expect(probes.running, isTrue);
    expect(network.calls, hasLength(6));
    network.tasks.last.complete(_Socket());
    await tester.pump();
    await next;
    expect(probes.best(client.profiles), client.profiles.first);
    expect(probes.label(replacement), isNull);
    expect(MobileProbes.lastLabel(client, replacement), isNull);
  });

  test(
    'HTTPS shortlist cannot reuse TCP labels across profiles or batches',
    () async {
      final probes = MobileProbes(client, connect: network.connect);
      addTearDown(probes.dispose);
      final first = client.profiles.first;
      final alias = parseProfile('trojan://other@a.invalid:443#Alias');
      client.profiles.add(alias);
      final run = probes.start([first]);
      network.tasks.single.complete(_Socket());
      await run;
      expect(probes.latestMs(first), greaterThanOrEqualTo(0));
      expect(probes.label(alias), probes.label(first));
      expect(probes.latestMs(alias), isNull);

      final next = probes.start([alias]);
      expect(probes.latestMs(first), isNull);
      probes.cancel();
      await next;
      expect(probes.latestMs(first), isNull);
      expect(probes.latestMs(alias), isNull);
      expect(probes.label(first), isNotNull);
    },
  );

  test('VMess DNS case aliases share one measurement per port', () async {
    final vmess = base64.encode(
      utf8.encode(
        jsonEncode({
          'add': 'A.INVALID',
          'port': '443',
          'id': '00000000-0000-4000-8000-000000000001',
        }),
      ),
    );
    final rows = [
      client.profiles.first,
      parseProfile('vmess://$vmess'),
      parseProfile('socks5://a.invalid:1080'),
    ];
    client.profiles
      ..clear()
      ..addAll(rows);
    final probes = MobileProbes(client, connect: network.connect);
    addTearDown(probes.dispose);
    final run = probes.start(rows);
    for (final task in network.tasks) {
      task.complete(_Socket());
    }
    await run;
    expect(network.calls, [('a.invalid', 443), ('a.invalid', 1080)]);
    expect(probes.summary(rows), (total: 2, answered: 2, failed: 0));
    expect(probes.label(rows.first), probes.label(rows[1]));
  });

  testWidgets('500 rows use four workers, timeout advances and cancel drains', (
    tester,
  ) async {
    client.profiles
      ..clear()
      ..addAll(
        List.generate(500, (i) => parseProfile('socks5://node$i.invalid:1080')),
      );
    final probes = MobileProbes(client, connect: network.connect);
    addTearDown(probes.dispose);
    final batch = probes.start(client.profiles);
    await tester.pump();
    expect(network.calls, hasLength(4));
    expect(probes.label(client.profiles.first), 'Проверка TCP…');
    expect(probes.label(client.profiles.last), 'В очереди TCP');
    await tester.pump(const Duration(seconds: 3));
    expect(network.cancelled, 4);
    expect(network.calls, hasLength(8));
    expect(probes.completed, 4);
    probes.cancel();
    await tester.pump();
    await batch;
    expect(network.cancelled, 8);
    expect(network.calls, hasLength(8));
    expect(probes.running, isFalse);
  });

  testWidgets(
    'a changed subscription cancels pending and skips replaced targets',
    (tester) async {
      final probes = MobileProbes(client, connect: network.connect);
      addTearDown(probes.dispose);
      final batch = probes.start(client.profiles);
      await tester.pump();
      client.profiles[0] = client.profiles[0].copyWith(
        uri: 'socks5://new.invalid:8080',
      );
      client.notifyListeners();
      await tester.pump();
      await batch;
      expect(network.cancelled, 2);
      expect(probes.label(client.profiles.first), isNull);
      expect(probes.running, isFalse);
      for (final state in [
        'offline',
        'connecting',
        'reconnecting',
        'disconnecting',
      ]) {
        client.state = state;
        await probes.start(client.profiles);
      }
      expect(network.calls, hasLength(2));
    },
  );

  testWidgets('leaving the page cancels sockets and ignores late completions', (
    tester,
  ) async {
    final dial = Completer<ConnectionTask<Socket>>();
    final socket = _Socket();
    var cancelled = false;
    final probes = MobileProbes(client, connect: (_, _) => dial.future);
    final batch = probes.start([client.profiles.first]);
    probes.dispose();
    dial.complete(
      ConnectionTask.fromSocket(
        Future<Socket>.value(socket),
        () => cancelled = true,
      ),
    );
    await tester.pump();
    await batch;
    expect(cancelled, isTrue);
    expect(socket.destroyed, isTrue);
    final next = MobileProbes(client, connect: network.connect);
    addTearDown(next.dispose);
    expect(next.label(client.profiles.first), isNull);
  });

  test('deduplicate TCP addresses, keep history only for this client and order by time', () async {
    client.profiles.add(parseProfile('http://a.invalid:443#Alias'));
    final probes = MobileProbes(client, connect: network.connect);
    final run = probes.start(client.profiles);
    expect(network.calls, hasLength(2));
    network.tasks.last.complete(_Socket());
    await Future<void>.delayed(const Duration(milliseconds: 30));
    final pending = client.profiles.toList();
    probes.sort(pending);
    expect(pending.first.name, 'Alias');
    network.tasks.first.complete(_Socket());
    await run;
    probes.dispose();
    final next = MobileProbes(client, connect: network.connect);
    addTearDown(next.dispose);
    final rows = client.profiles.toList();
    next.sort(rows);
    expect(rows.first.name, 'Beta');
    expect(rows.last.name, 'Gamma');
    expect(next.label(client.profiles.first), next.label(client.profiles.last));
  });
}
