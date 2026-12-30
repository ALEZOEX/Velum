import 'dart:io';
import 'dart:ui' show SemanticsAction;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:velum/arena_routing.dart';
import 'package:velum/client.dart';
import 'package:velum/route_profiles.dart';

void main() {
  testWidgets(
    'missing GeoIP keeps the running VPN and previous route visible',
    (tester) async {
      const server = Profile('socks5://example.org:443', 'test', id: 'local');
      const candidate = RouteProfile('GeoIP RU', 'rules', [
        {'type': 'geoip', 'action': 'direct', 'value': 'ru'},
      ]);
      final commands = <String>[];
      final client = VelumClient.android(
        directory: Directory('unused'),
        request: (method, _) async {
          commands.add(method);
          return switch (method) {
            'status' => {
              'state': 'running',
              'activeProfile': server.fingerprint,
              'mode': 'tun',
            },
            'geodata' => {'entries': []},
            _ => throw StateError('Unexpected command: $method'),
          };
        },
      );
      addTearDown(client.dispose);
      client.profiles.add(server);
      client.settings['routeProfiles'] = [candidate.toJson()];
      await client.refresh();
      tester.view.physicalSize = const Size(360, 640);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: ArenaRouting(client: client, onBack: () {}),
          ),
        ),
      );
      await tester.pumpAndSettle();
      // A screen reader or UI driver taps the profile's reported centre.
      // It must land on the picker even while the mode switch is disabled.
      final name = find.text(defaultRouteProfile);
      final tile = find.ancestor(of: name, matching: find.byType(ListTile));
      final node = tester.getSemantics(name);
      expect(node.getSemanticsData().hasAction(SemanticsAction.tap), isTrue);
      expect(node.label.split('\n'), contains('Выбор профиля · 2'));
      expect(node.rect.size, tester.getSize(tile));
      await tester.tapAt(tester.getCenter(tile));
      await tester.pumpAndSettle();
      await tester.tap(find.text(candidate.name));
      await tester.pumpAndSettle();
      commands.clear();
      await tester.tap(find.text('Переподключиться'));
      await tester.pumpAndSettle();

      expect(commands, ['geodata', 'status']);
      expect(client.running, isTrue);
      expect(client.activeProfile, server.fingerprint);
      expect(client.settings['routeProfile'], defaultRouteProfile);
      expect(find.text(defaultRouteProfile), findsOneWidget);
      expect(find.textContaining('Применён профиль'), findsNothing);
      expect(
        find.descendant(
          of: find.byType(SnackBar),
          matching: find.textContaining(
            'Установите проверенный набор GeoIP «ru»',
          ),
        ),
        findsOneWidget,
      );
    },
  );
}
