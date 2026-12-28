import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:velum/client.dart';
import 'package:velum/imports.dart';
import 'package:velum/mobile_servers.dart';

class _Client extends VelumClient {
  _Client()
    : super.android(
        directory: Directory('unused'),
        request: (_, _) => fail('Unexpected platform call'),
      );

  final calls = <String>[];
  final pending = Completer<void>();

  @override
  Future<void> updateSubscription(String id) async {
    calls.add(id);
    updatingSubscriptions.add(id);
    notifyListeners();
    try {
      await pending.future;
      throw const FormatException('private-response');
    } finally {
      updatingSubscriptions.remove(id);
      notifyListeners();
    }
  }
}

void main() {
  testWidgets(
    'refresh targets only the filtered source and guards repeat taps',
    (t) async {
      final client = _Client()..state = 'disconnected';
      addTearDown(client.dispose);
      for (final id in ['Alpha', 'Beta']) {
        client.subscriptions.add(
          Subscription(
            id: id,
            title: id,
            url: 'https://$id.invalid/private-token',
          ),
        );
        client.profiles.add(
          parseProfile(
            'vless://test@$id.invalid:443#Node-$id',
            subscriptionId: id,
          ),
        );
      }
      await t.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: ListenableBuilder(
              listenable: client,
              builder: (_, _) => MobileServers(
                client: client,
                onSelected: () => fail('Unexpected selection'),
                onImport: () => fail('Unexpected import'),
              ),
            ),
          ),
        ),
      );
      await t.pumpAndSettle();
      final refresh = find.byTooltip('Обновить подписку');
      expect(refresh, findsNothing);
      await t.tap(find.byType(DropdownButton<String>));
      await t.pumpAndSettle();
      await t.tap(find.text('Beta').last);
      await t.pumpAndSettle();
      expect(t.getSize(refresh).shortestSide, greaterThanOrEqualTo(48));
      final position = t.getCenter(refresh);
      await t.tap(refresh);
      await t.pump();
      expect(client.calls, ['Beta']);
      expect(find.byTooltip('Обновление…'), findsOneWidget);
      await t.tapAt(position);
      await t.pump();
      expect(client.calls, ['Beta']);
      client.pending.complete();
      await t.pumpAndSettle();
      expect(
        find.textContaining('Не удалось обновить подписку.'),
        findsOneWidget,
      );
      expect(find.textContaining('private-'), findsNothing);
      expect(refresh, findsOneWidget);
    },
  );
}
