import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:velum/arena_connection.dart';
import 'package:velum/client.dart';
import 'package:velum/xray_subscription.dart';

const first = 'vless://first@example.invalid:443?type=xhttp&security=tls';
const second = 'vless://second@example.invalid:443?type=xhttp&security=tls';
const quic = '$first&alpn=h3';

class _Client extends VelumClient {
  _Client(DaemonRequest request)
    : super(directory: Directory('unused'), daemonRequest: request) {
    state = 'disconnected';
    profiles.addAll([
      const Profile(first, 'West', id: '1', subscriptionId: 's', latencyMs: 1),
      const Profile(second, 'East', id: '2', subscriptionId: 's'),
      const Profile(quic, 'QUIC', id: '3', subscriptionId: 's', latencyMs: 2),
      const Profile(
        'hy2://test@udp.invalid:443',
        'UDP',
        id: '4',
        subscriptionId: 's',
      ),
      for (var i = 4; i < 193; i++)
        Profile(
          'socks5://other.invalid:$i',
          'Extra $i',
          id: 'extra$i',
          subscriptionId: 's',
        ),
    ]);
    subscriptions.add(
      Subscription(
        id: 's',
        title: 'Source',
        url: 'https://unused.invalid',
        autoTitle: 'Quantum | Авто',
        autoTransports: profiles
            .take(4)
            .map((p) => subscriptionTransportDigest(p.uri))
            .toSet(),
      ),
    );
  }

  int saves = 0;
  Completer<void>? queue;
  void publish() => notifyListeners();

  @override
  Future<bool> selectAutomatic(
    Profile source,
    Profile target, {
    required bool Function() allowed,
  }) async {
    await queue?.future;
    if (!allowed()) return false;
    saves++;
    selected = profiles.indexOf(target);
    notifyListeners();
    return true;
  }

  @override
  Future<void> activateProfile(int index) => fail('Unexpected activation');
}

void main() {
  test('XHTTP follows native TLS and ALPN rules for TCP', () {
    for (final uri in [
      quic,
      '$first&%61lpn=h%33',
      quic.replaceFirst('xhttp', 'splithttp'),
      '$first&type=tcp&alpn=h3',
    ]) {
      expect(Profile(uri, '').tcpProbeSupported, isFalse);
    }
    for (final uri in [
      first,
      '$first&alpn=h3%2Ch2',
      '$first#label&alpn=h3',
      quic.replaceFirst('tls', 'reality'),
    ]) {
      expect(Profile(uri, '').tcpProbeSupported, isTrue);
    }
  });

  late _Client client;
  final requests = <String>[];
  final responses = <String, int>{};
  Completer<void>? gate;
  final choose = find.text('Проверить и выбрать');

  Future<void> mount(
    WidgetTester tester, {
    String state = 'disconnected',
    bool udp = false,
  }) async {
    requests.clear();
    responses.clear();
    gate = null;
    client = _Client((path, body) async {
      final uri = body?['uri'] as String?;
      requests.add(path == 'probe' ? uri! : path);
      await gate?.future;
      return {'ok': responses.containsKey(uri), 'latencyMs': responses[uri]};
    })..state = state;
    if (udp) client.profiles.removeWhere((p) => p.tcpProbeSupported);
    addTearDown(client.dispose);
    tester.view.physicalSize = const Size(540, 940);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: ArenaConnection(
            client: client,
            onImport: () {},
            onSubscriptions: () {},
            onInspect: (_) {},
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(requests, isEmpty);
  }

  testWidgets(
    'explicit Auto uses only fresh provider TCP results among 193 profiles',
    (tester) async {
      await mount(tester);
      expect(find.text('Quantum | Авто'), findsOneWidget);
      expect(find.text('Auto · TCP 2 из 4'), findsOneWidget);
      expect(find.text('TCP 2 мс'), findsNothing);
      expect(find.text('· XHTTP · H3 · TLS'), findsOneWidget);
      expect(find.text('· UDP'), findsOneWidget);
      responses[second] = 19;
      await tester.tap(choose);
      await tester.pumpAndSettle();
      expect(requests, [first, second]);
      expect(client.selected, 1);
      expect(client.saves, 1);
      expect(find.text('Auto · выбран East · TCP 19 мс'), findsOneWidget);
      responses[first] = 19;
      await tester.tap(choose);
      await tester.pumpAndSettle();
      expect(client.selected, 1);
      expect(client.saves, 1);
    },
  );

  testWidgets('no answers leaves selection alone and ignores cached latency', (
    tester,
  ) async {
    await mount(tester);
    await tester.tap(choose);
    await tester.pumpAndSettle();
    expect(client.saves, 0);
    expect(
      find.text('Auto · ни один сервер не ответил по TCP'),
      findsOneWidget,
    );
  });

  testWidgets('UDP group and full-list button do not probe', (tester) async {
    await mount(tester, udp: true);
    expect(choose, findsNothing);
    expect(find.text('Проверка TCP недоступна'), findsOneWidget);
    expect(find.byTooltip('Нет серверов для проверки TCP'), findsOneWidget);
    expect(find.text('TCP 2 мс'), findsNothing);
  });

  testWidgets('a pending desktop request can only be cancelled from home', (
    tester,
  ) async {
    await mount(tester);
    client.status = {'state': 'disconnected', 'connectionPending': true};
    client.publish();
    await tester.pump();
    expect(choose, findsNothing);
    expect(find.text('Отменить подключение'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('arena-power')));
    await tester.pumpAndSettle();
    expect(requests, ['disconnect']);
  });

  for (final state in ['offline', 'running', 'connecting']) {
    testWidgets('Auto unavailable while $state', (tester) async {
      await mount(tester, state: state);
      expect(choose, findsNothing);
    });
  }

  for (final scenario in ['connect', 'replace', 'manual', 'queued']) {
    testWidgets('discard pending Auto on $scenario', (tester) async {
      await mount(tester);
      responses[second] = 10;
      final wait = Completer<void>();
      if (scenario == 'queued') {
        client.queue = wait;
      } else {
        gate = wait;
      }
      await tester.tap(choose);
      await tester.pump();
      expect(requests, [first, second]);
      if (scenario == 'replace') {
        client.profiles[1] = client.profiles[1].copyWith(uri: first);
      } else if (scenario == 'manual') {
        client.selected = 2;
      } else {
        client.state = 'running';
      }
      client.publish();
      wait.complete();
      await tester.pumpAndSettle();
      expect(client.saves, 0);
      expect(client.selected, scenario == 'manual' ? 2 : 0);
    });
  }
}
