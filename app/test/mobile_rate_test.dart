import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:velum/client.dart';
import 'package:velum/mobile.dart';

void main() {
  testWidgets('traffic rates follow the current Android session and source', (
    tester,
  ) async {
    late Map<String, dynamic> status;
    final client = VelumClient.android(
      directory: Directory('unused'),
      request: (method, body) async => status,
    );
    addTearDown(client.dispose);
    tester.view.physicalSize = const Size(320, 568);
    tester.view.devicePixelRatio = 1;
    tester.platformDispatcher.textScaleFactorTestValue = 1.75;
    addTearDown(tester.view.reset);
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    await tester.pumpWidget(MobileApp(client: client));

    Future<void> poll(Object? traffic, {String state = 'running'}) async {
      status = {'state': state, 'uptimeSeconds': 12, 'traffic': traffic};
      await client.refresh();
      await tester.pumpAndSettle();
    }

    const total = {'source': 'tun', 'bytes': 1048576};
    const sample = {...total, 'downloadRate': 2048, 'uploadRate': 150};
    await poll(sample);
    expect(
      find.text('Трафик VPN-интерфейса за сеанс · 1.0 МБ'),
      findsOneWidget,
    );
    expect(find.text('Приём 2 КБ/с'), findsOneWidget);
    expect(find.text('Отдача 150 Б/с'), findsOneWidget);
    expect(find.textContaining('служебные запросы'), findsNothing);

    await poll({...sample, 'source': 'uid', 'downloadRate': 0});
    expect(find.text('Трафик Velum (UID) за сеанс · 1.0 МБ'), findsOneWidget);
    expect(find.textContaining('служебные запросы'), findsOneWidget);
    expect(find.text('Приём 0 Б/с'), findsOneWidget);
    expect(find.text('Отдача 150 Б/с'), findsOneWidget);
    expect(tester.takeException(), isNull);

    // Older services and the first sample after a gap have only a total.
    for (final partial in [
      total,
      {...total, 'downloadRate': 120},
      {...sample, 'uploadRate': -1},
      {...sample, 'downloadRate': '2048'},
    ]) {
      await poll(partial);
      expect(find.textContaining('за сеанс'), findsOneWidget);
      expect(find.textContaining('/с'), findsNothing);
    }

    await poll({...sample, 'source': 'device'});
    expect(find.textContaining('/с'), findsNothing);
    await poll(sample);
    await poll(null);
    expect(find.textContaining('/с'), findsNothing);
    for (final state in ['offline', 'reconnecting', 'disconnected']) {
      await poll(sample, state: state);
      expect(find.textContaining('/с'), findsNothing);
      expect(find.textContaining('за сеанс'), findsNothing);
    }
  });
}
