import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:velum/imports.dart';

Map<String, dynamic> _out(int i, {Object? mux}) {
  final reality = i % 4 >= 2;
  final provider = i < 94 ? 'north' : 'south';
  return {
    'tag': i.isEven ? 'TCP' : 'XHTTP',
    'protocol': 'vless',
    'mux': ?mux,
    'settings': {
      'address': '192.0.2.1',
      'port': 443,
      'id': '00000000-0000-4000-8000-000000000001',
    },
    'streamSettings': {
      'network': i.isEven ? 'tcp' : 'xhttp',
      'security': reality ? 'reality' : 'tls',
      (reality ? 'realitySettings' : 'tlsSettings'): {
        'serverName': 'edge${i % 94}.$provider.invalid',
        if (reality) ...{
          'fingerprint': 'chrome',
          'publicKey': 'AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA',
        },
      },
      if (i.isOdd) 'xhttpSettings': {'host': 'cdn.invalid', 'path': '/edge'},
    },
  };
}

void main() {
  test('Omitted mux.enabled preserves 188 profiles from one merged feed', () {
    String feed(bool defaults) => jsonEncode([
      for (var i = 0; i < 188; i += 2)
        {
          'remarks': 'Shared',
          'outbounds': [
            _out(i, mux: defaults ? {} : null),
            _out(i + 1, mux: defaults ? {'concurrency': 8} : null),
            {'tag': 'direct', 'protocol': 'freedom'},
            {'tag': 'block', 'protocol': 'blackhole'},
          ],
        },
    ]);
    final before = parseSubscription(feed(false), subscriptionId: 'merged');
    final after = parseSubscription(feed(true), subscriptionId: 'merged');
    expect(after.received, 188);
    expect(after.profiles.map((p) => p.id).toSet(), hasLength(188));
    expect(after.profiles.map((p) => p.id), before.profiles.map((p) => p.id));
    for (final (i, profile) in after.profiles.indexed) {
      final provider = i < 94 ? 'north' : 'south';
      expect(profile.sni, 'edge${i % 94}.$provider.invalid');
      expect(profile.name, i.isEven ? 'TCP' : 'XHTTP');
      final query = Uri.parse(profile.uri).queryParameters;
      expect(query['host'], i.isOdd ? 'cdn.invalid' : null);
      expect(query['security'], i % 4 >= 2 ? 'reality' : 'tls');
    }
  });

  test('Active, ambiguous and unknown mux settings still abort the feed', () {
    for (final mux in [
      {'enabled': true},
      {'enabled': false, 'Enabled': true},
      {'enabled': 'false'},
      {'enabled': null},
      {'unknown': true},
    ]) {
      expect(
        () => parseSubscription(jsonEncode([_out(0), _out(1, mux: mux)])),
        throwsFormatException,
      );
    }
  });
}
