import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:velum/client.dart';
import 'package:velum/imports.dart';
import 'package:velum/mobile.dart';
import 'package:velum/mobile_probes.dart';

class _Socket extends Fake implements Socket {
  @override
  void destroy() {}
}

class _Client extends VelumClient {
  _Client(DaemonRequest request)
    : super.android(directory: Directory('unused'), request: request) {
    state = 'disconnected';
    profiles.addAll([
      parseProfile(
        'vless://synthetic@192.0.2.1:443?security=tls&type=tcp&sni=front.invalid#Север',
      ),
      parseProfile('trojan://synthetic@192.0.2.2:443#Прочие'),
      parseProfile(
        'vless://synthetic@192.0.2.1:443?security=tls&type=xhttp&host=unused.invalid'
        '&sni=front.${'same-region.' * 5}end.invalid#Север',
      ).copyWith(favorite: true),
    ]);
  }

  final selections = <int>[];

  // Keep the real Android activation and confirmation path, skip file I/O.
  @override
  Future<void> select(int index) async {
    selections.add(index);
    selected = index;
    notifyListeners();
  }
}

void main() {
  late _Client client;
  late Completer<Map<String, dynamic>> response;
  final calls = <String>[];
  final favorites = find.text('Избранное');
  final sheet = find.byKey(const ValueKey('favorite-servers'));
  Finder inSheet(Finder finder) => find.descendant(of: sheet, matching: finder);
  final alternative = inSheet(
    find.widgetWithText(ListTile, 'VLESS · XHTTP · TLS'),
  );

  Future<void> open(
    WidgetTester t, {
    bool compact = false,
    bool running = false,
  }) async {
    calls.clear();
    response = Completer();
    client = _Client((method, body) async {
      calls.add(method);
      if (method == 'status') return client.status;
      expect(method, 'connect');
      expect(body?['uri'], client.profiles.last.uri);
      return response.future;
    });
    addTearDown(client.dispose);
    if (running) {
      client.profiles.first = client.profiles.first.copyWith(favorite: true);
      client
        ..state = 'running'
        ..status = {
          'state': 'running',
          'activeProfile': client.profiles.first.fingerprint,
        };
    }
    t.view.physicalSize = compact ? const Size(320, 568) : const Size(390, 844);
    t.view.devicePixelRatio = 1;
    t.platformDispatcher.textScaleFactorTestValue = compact ? 2 : 1;
    addTearDown(t.view.reset);
    addTearDown(t.platformDispatcher.clearTextScaleFactorTestValue);
    await t.pumpWidget(MobileApp(client: client));
    await t.pumpAndSettle();
    expect(favorites.hitTestable(), findsOneWidget);
    expect(
      t.getCenter(favorites).dy,
      greaterThan(t.view.physicalSize.height / 2),
    );
    final button = find.ancestor(
      of: favorites,
      matching: find.bySubtype<TextButton>(),
    );
    expect(t.getSize(button).shortestSide, greaterThanOrEqualTo(48));
    await t.tap(favorites);
    await t.pumpAndSettle();
    expect(sheet, findsOneWidget);
  }

  testWidgets('TCP history sorts only favorites below the current profile', (
    t,
  ) async {
    await open(t);
    await t.binding.handlePopRoute();
    await t.pumpAndSettle();
    final udp = parseProfile('hy2://fake@192.0.2.1:443#UDP')
        .copyWith(favorite: true);
    client.profiles[1] = client.profiles[1].copyWith(favorite: true);
    client.profiles.insert(2, udp);
    final original = client.profiles.toList();
    final dials = <String>[];
    final probes = MobileProbes(
      client,
      connect: (host, port) async {
        dials.add(host);
        if (host == '192.0.2.2') throw const SocketException('unavailable');
        return ConnectionTask.fromSocket(
          Future<Socket>.value(_Socket()),
          () {},
        );
      },
    );
    await probes.start(client.profiles);
    probes.dispose();
    client.notifyListeners();
    await t.pumpAndSettle();
    final success = RegExp(r'^Последний замер TCP · <?[0-9]+ мс');
    final history = find.byTooltip(success);
    final selectedHistory = find.descendant(
      of: find.byKey(const ValueKey('quick-server')),
      matching: history,
    );
    expect(selectedHistory, findsOneWidget);
    // The alternate profile shares the measured endpoint with the selection.
    final other = find.byKey(ObjectKey(client.profiles.last));
    await t.dragUntilVisible(
      other,
      find.byKey(const ValueKey('home-feed')),
      const Offset(0, -160),
    );
    await t.pumpAndSettle();
    expect(other.hitTestable(), findsOneWidget);
    expect(
      find.descendant(
        of: other,
        matching: history,
      ),
      findsOneWidget,
    );
    await t.tap(favorites);
    await t.pumpAndSettle();
    final sort = find.text('По задержке TCP');
    List<Profile> order() => t
        .widgetList<ListTile>(
          find.descendant(of: sheet, matching: find.byType(ListTile)),
        )
        .map((tile) => (tile.key as ObjectKey).value as Profile)
        .toList();
    expect(order(), original);
    expect(inSheet(find.text('UDP · TCP не проверяется')), findsOneWidget);
    expect(
      inSheet(find.text('Последний замер TCP · нет соединения')),
      findsOneWidget,
    );
    await t.tap(sort);
    await t.pumpAndSettle();
    expect(order().take(2), [original.first, original.last]);
    expect(
      find.descendant(of: alternative, matching: find.textContaining(success)),
      findsOneWidget,
    );
    await t.tap(sort);
    await t.pumpAndSettle();
    expect(order(), original);
    expect(client.selections, isEmpty);
    await t.tap(sort);
    await t.pumpAndSettle();
    await t.tap(alternative);
    await t.pumpAndSettle();
    expect(client.selections, [3]);
    expect(client.profiles, orderedEquals(original));
    expect(selectedHistory, findsOneWidget);
    expect(dials, ['192.0.2.1', '192.0.2.2']);
    expect(calls, isEmpty);
    expect(t.takeException(), isNull);
  });

  testWidgets(
    'Inspect a favorite on a narrow phone and select without starting VPN',
    (t) async {
      await open(t, compact: true);
      expect(find.text('Прочие'), findsNothing);
      expect(
        find.descendant(of: sheet, matching: find.text('VLESS · TCP · TLS')),
        findsOneWidget,
      );
      expect(find.bySemanticsLabel(RegExp('Текущий сервер')), findsOneWidget);
      final info = find.descendant(
        of: alternative,
        matching: find.byTooltip('Параметры сервера'),
      );
      await t.ensureVisible(info);
      await t.pumpAndSettle();
      expect(t.getSize(info).shortestSide, greaterThanOrEqualTo(48));
      await t.tap(info);
      await t.pumpAndSettle();
      expect(find.text('192.0.2.1:443'), findsOneWidget);
      expect(
        t.widget<EditableText>(find.text(client.profiles.last.sni)).maxLines,
        isNull,
      );
      expect(find.textContaining('synthetic'), findsNothing);
      expect(find.textContaining('unused.invalid'), findsNothing);
      expect(client.selections, isEmpty);
      final choose = find.text('Выбрать сервер');
      await t.ensureVisible(choose);
      await t.pumpAndSettle();
      await t.tap(choose);
      await t.pumpAndSettle();
      expect(client.selections, [2]);
      expect(calls, isEmpty);
      expect(sheet, findsNothing);
      expect(find.text('VPN выключен'), findsOneWidget);
      expect(find.text('VLESS · XHTTP · TLS'), findsOneWidget);
      expect(t.takeException(), isNull);
    },
  );

  testWidgets('Direct home selection waits for the running tunnel to switch', (
    t,
  ) async {
    await open(t, running: true);
    await t.binding.handlePopRoute();
    await t.pumpAndSettle();
    final inline = find.byKey(ObjectKey(client.profiles.last));
    await t.ensureVisible(inline);
    await t.pumpAndSettle();
    await t.tap(inline);
    await t.pump();
    expect(calls, ['connect']);
    expect(client.selected, 0);
    response.complete({
      'state': 'running',
      'activeProfile': client.profiles.last.fingerprint,
    });
    await t.pumpAndSettle();
    expect(client.selections, [2]);
    expect(client.running, isTrue);
    expect(calls, ['connect']);
  });

  testWidgets(
    'Double tap switches the live tunnel once, only after confirmation',
    (t) async {
      await open(t, running: true);
      expect(
        find.descendant(of: sheet, matching: find.byType(ListTile)),
        findsNWidgets(2),
      );
      expect(alternative.hitTestable(), findsOneWidget);
      final point = t.getCenter(alternative);
      await t.tapAt(point);
      await t.tapAt(point);
      await t.pump();
      expect(calls, ['connect']);
      expect(client.selected, 0);
      response.complete({
        'state': 'running',
        'activeProfile': client.profiles.last.fingerprint,
      });
      await t.pumpAndSettle();
      expect(client.selections, [2]);
      expect(sheet, findsNothing);
      expect(calls, ['connect']);
      expect(t.takeException(), isNull);
    },
  );

  testWidgets('A rejected favorite leaves the current tunnel selected', (
    t,
  ) async {
    await open(t, running: true);
    await t.tap(alternative);
    await t.pump();
    response.completeError(const FormatException('Не удалось сменить сервер.'));
    await t.pumpAndSettle();
    expect(calls, ['connect', 'status']);
    expect(client.selections, isEmpty);
    expect(client.selected, 0);
    expect(find.text('VLESS · TCP · TLS'), findsOneWidget);
    expect(find.text('Не удалось сменить сервер.'), findsWidgets);
  });

  testWidgets(
    'An open favorites list respects Android recovery and profile changes',
    (t) async {
      await open(t);
      client.state = 'reconnecting';
      client.notifyListeners();
      await t.pumpAndSettle();
      await t.tapAt(t.getCenter(alternative));
      await t.pumpAndSettle();
      expect(client.selections, isEmpty);
      expect(sheet, findsOneWidget);
      client.state = 'disconnected';
      client.notifyListeners();
      await t.pumpAndSettle();
      client.profiles.last = client.profiles.last.copyWith(
        uri: 'socks5://192.0.2.8:1080',
      );
      await t.tap(alternative);
      await t.pumpAndSettle();
      expect(client.selections, isEmpty);
      expect(calls, isEmpty);
      expect(t.takeException(), isNull);
    },
  );
}
