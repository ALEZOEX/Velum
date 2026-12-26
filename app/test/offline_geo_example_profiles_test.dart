import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:velum/route_exchange.dart';
import 'package:velum/route_rules.dart';

void main() {
  const ru = {'type': 'geoip', 'value': 'ru', 'action': 'direct'};
  const examples = {
    'ru-direct.json': [ru],
    'games-proxy-ru-direct.json': [
      {'type': 'geosite', 'value': 'steam', 'action': 'proxy'},
      {'type': 'geosite', 'value': 'epicgames', 'action': 'proxy'},
      ru,
    ],
  };

  for (final entry in examples.entries) {
    for (final android in [false, true]) {
      test('import ${entry.key} offline (android: $android)', () {
        final source = File('../docs/examples/routing/${entry.key}')
            .readAsStringSync();
        final RouteCatalog catalog = {};
        for (final rule in entry.value) {
          (catalog[rule['type']!] ??= <String>{}).add(rule['value']!);
        }
        final profile = importRouting(
          source,
          android: android,
          catalog: catalog,
        );
        expect(profile.mode, 'rules');
        expect(profile.rules, entry.value);

        // A missing exception must never silently expose the broader direct rule.
        for (final rule in entry.value) {
          final type = rule['type']!;
          final incomplete = {
            ...catalog,
            type: catalog[type]!.difference({rule['value']!}),
          };
          expect(
            () => importRouting(source, android: android, catalog: incomplete),
            throwsFormatException,
            reason: 'Missing $type:${rule['value']}',
          );
        }
      });
    }
  }
}
