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
    var requests = 0;
    final client = VelumClient.android(
      directory: Directory('unused'),
      request: (method, body) async {
        requests++;
        return status;
      },
    );
    addTearDown(client.dispose);
    tester.view.physicalSize = const Size(320, 568);
    tester.view.devicePixelRatio = 1;
    tester.platformDispatcher.textScaleFactorTestValue = 2;
    addTearDown(tester.view.reset);
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    await tester.pumpWidget(MobileApp(client: client));

    Future<void> poll(
      Object? traffic, {
      String state = 'running',
      int uptime = 12,
    }) async {
      status = {'state': state, 'uptimeSeconds': uptime, 'traffic': traffic};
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

    final totalLabel = find.textContaining('за сеанс');
    await tester.ensureVisible(totalLabel);
    await tester.tap(totalLabel);
    await tester.pumpAndSettle();
    expect(requests, 1);
    expect(find.textContaining('в сумме · 1048576 Б'), findsOneWidget);
    expect(find.textContaining('между двумя'), findsOneWidget);

    await poll({
      'source': 'tun',
      'bytes': 2621440,
      'downloadRate': 524288,
      'uploadRate': 0,
    }, uptime: 15);
    expect(find.textContaining('за сеанс · 2.5 МБ'), findsOneWidget);
    expect(find.textContaining('в сумме · 2621440 Б'), findsOneWidget);
    expect(find.textContaining('в сумме · 1048576 Б'), findsNothing);
    expect(find.text('Приём 512 КБ/с'), findsOneWidget);
    expect(find.text('Отдача 0 Б/с'), findsOneWidget);
    expect(find.text('Приём 2 КБ/с'), findsNothing);
    expect(find.text('Отдача 150 Б/с'), findsNothing);

    // The same server can start another session between two status polls.
    await poll({'source': 'tun', 'bytes': 64}, uptime: 1);
    expect(find.textContaining('за сеанс · 64 Б'), findsOneWidget);
    expect(find.textContaining('в сумме'), findsNothing);
    expect(find.textContaining('/с'), findsNothing);

    await poll(sample, uptime: -1);
    expect(find.textContaining('за сеанс'), findsNothing);
    expect(find.textContaining('/с'), findsNothing);
    expect(find.textContaining('59:59'), findsNothing);

    await poll({...sample, 'source': 'uid', 'downloadRate': 0});
    expect(find.text('Трафик Velum (UID) за сеанс · 1.0 МБ'), findsOneWidget);
    expect(find.textContaining('служебные запросы'), findsOneWidget);
    expect(find.text('Приём 0 Б/с'), findsOneWidget);
    expect(find.text('Отдача 150 Б/с'), findsOneWidget);
    await tester.ensureVisible(totalLabel);
    await tester.tap(totalLabel);
    await tester.pumpAndSettle();
    expect(find.textContaining('в сумме · 1048576 Б'), findsOneWidget);
    await poll(sample);
    expect(find.textContaining('в сумме'), findsNothing);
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
