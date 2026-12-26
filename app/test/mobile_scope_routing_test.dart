import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:velum/arena_orb.dart';
import 'package:velum/client.dart';
import 'package:velum/imports.dart';
import 'package:velum/mobile.dart';
import 'package:velum/route_profiles.dart';

void main() {
  testWidgets('A held Android tunnel stops showing an active game route '
      'when the last selected package disappears', (t) async {
    final games = RouteProfile.import(
      File('../docs/examples/routing/five-games-proxy-ru-direct.json')
          .readAsStringSync(),
      android: true,
      catalog: const {
        'geosite': {'epicgames', 'steam', 'riot', 'xbox', 'playstation'},
        'geoip': {'ru'},
      },
    );
    final server = parseProfile('trojan://fake@192.0.2.1:443#Test');
    var status = <String, dynamic>{
      'state': 'running',
      'mode': 'tun',
      'serviceMode': 'android',
      'activeProfile': server.fingerprint,
      'verified': false,
      'uptimeSeconds': 10,
      'traffic': {'source': 'tun', 'bytes': 2048},
    };
    final commands = <String>[];
    final client = VelumClient.android(
      directory: Directory('unused'),
      request: (method, body) async {
        if (method == 'status') return status;
        commands.add(method);
        return {'state': 'disconnected'};
      },
    );
    addTearDown(client.dispose);
    client.profiles.add(server);
    client.settings.addAll(RoutingProfiles(games, const []).patch());
    await client.refresh();
    await t.pumpWidget(MobileApp(client: client));
    await t.pumpAndSettle();
    ArenaOrb orb() => t.widget<ArenaOrb>(find.byType(ArenaOrb));
    expect(orb().running, isTrue);
    expect(client.liveRouteSession, isNotNull);
    expect(find.textContaining('за сеанс'), findsOneWidget);

    // Mirror HOLD_SCOPE after the service checks the saved package identities.
    status = {
      'state': 'reconnecting',
      'mode': 'tun',
      'serviceMode': 'android',
      'scopeInvalid': true,
      'activeProfile': '',
      'verified': false,
      'error': 'Список приложений изменился.',
    };
    await client.refresh();
    await t.pumpAndSettle();
    expect(find.text('Туннель приостановлен'), findsOneWidget);
    expect(find.textContaining('Проверьте выбор приложений'), findsOneWidget);
    expect(find.textContaining('за сеанс'), findsNothing);
    expect(find.text('Соединение проверено'), findsNothing);
    expect(orb().running, isFalse);
    expect(orb().verified, isFalse);
    expect(client.liveRouteSession, isNull);
    expect(client.profileSelectionLocked, isTrue);
    expect(commands, isEmpty);

    await t.tap(find.byKey(const ValueKey('arena-power')));
    await t.pumpAndSettle();
    expect(commands, ['disconnect']);
    expect(find.text('VPN выключен'), findsOneWidget);
    expect(client.profileSelectionLocked, isFalse);
    expect(client.settings['routeProfile'], games.name);
    expect(client.settings['rules'], games.rules);
  });
}
