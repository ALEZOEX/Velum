import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:velum/arena_connection.dart';
import 'package:velum/client.dart';
import 'package:velum/xray_subscription.dart';

class _Client extends VelumClient {
  _Client(DaemonRequest request)
    : super(directory: Directory('unused'), daemonRequest: request) {
    state = 'disconnected';
    for (var i = 0; i < 6; i++) {
      profiles.add(
        Profile(
          'socks5://host$i.invalid:443',
          'Server $i',
          id: '$i',
          subscriptionId: 'a',
        ),
      );
    }
    subscriptions.addAll([
      Subscription(
        id: 'a',
        title: 'Alpha',
        url: 'https://a.invalid',
        autoTransports: profiles
            .map((p) => subscriptionTransportDigest(p.uri))
            .toSet(),
      ),
      Subscription(id: 'b', title: 'Beta', url: 'https://b.invalid'),
    ]);
  }

  void addStandalone() {
    profiles.add(const Profile('socks5://own.invalid:443', 'Own', id: 'own'));
    notifyListeners();
  }

  @override
  Future<bool> selectAutomatic(
    Profile source,
    Profile target, {
    required bool Function() allowed,
  }) async {
    if (!allowed()) return false;
    selected = profiles.indexOf(target);
    return true;
  }
}

void main() {
  for (final scenario in ['switch back', 'implicit change', 'cancel']) {
    testWidgets('Desktop Auto discards late results on $scenario', (
      tester,
    ) async {
      final gate = Completer<void>();
      final requests = <String>[];
      final client = _Client((path, body) async {
        expect(path, 'probe');
        final uri = body!['uri'] as String;
        requests.add(uri);
        await gate.future;
        return {'ok': true, 'latencyMs': uri.contains('host1.') ? 1 : 50};
      });
      addTearDown(client.dispose);
      tester.view.physicalSize = const Size(700, 1000);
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
      if (scenario == 'switch back') {
        await tester.tap(find.text('Alpha').first);
        await tester.pump();
      }
      await tester.tap(find.text('Проверить и выбрать'));
      await tester.pump();
      expect(requests, hasLength(4));
      if (scenario == 'switch back') {
        await tester.tap(find.text('Beta'));
        await tester.pump();
        await tester.tap(find.text('Alpha'));
      } else if (scenario == 'implicit change') {
        client.addStandalone();
      } else {
        await tester.tap(find.text('Отменить проверку'));
      }
      await tester.pump();
      gate.complete();
      await tester.pumpAndSettle();
      expect(client.selected, 0);
      expect(requests, hasLength(4));
      expect(find.textContaining('Auto · выбран'), findsNothing);
      expect(find.textContaining('ни один сервер'), findsNothing);
      if (scenario != 'implicit change') {
        await tester.tap(find.text('Проверить и выбрать'));
        await tester.pumpAndSettle();
        expect(client.selected, 1);
      }
    });
  }
}
