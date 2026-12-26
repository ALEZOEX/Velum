import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:velum/imports.dart';
import 'package:velum/xray_subscription.dart';

const _id = '00000000-0000-4000-8000-000000000001';
const _empty = {
  'inbounds': [],
  'routing': {'rules': []},
};

String _body(Map<String, dynamic> third, {bool bare = false}) => jsonEncode([
  for (var i = 1; i <= 188; i++)
    {
      'remarks': 'private-$i',
      'outbounds': [
        {
          'protocol': 'vless',
          'settings': {'address': '192.0.2.1', 'port': 443, 'id': _id},
          'streamSettings': {
            'network': i.isOdd ? 'tcp' : 'xhttp',
            'security': 'tls',
            'tlsSettings': {'serverName': 'private-$i.invalid'},
            if (i.isEven) 'xhttpSettings': {'path': '/private'},
          },
        },
        {'tag': 'direct', 'protocol': 'freedom'},
      ],
      if (i == 3) ...third else if (!bare) ..._empty,
    },
]);

void main() {
  test('Empty listeners and rules preserve all 188 independent profiles', () {
    final baseline = parseSubscription(_body({}, bare: true)).profiles;
    final profiles = parseSubscription(_body(_empty)).profiles;
    expect(profiles, hasLength(188));
    expect(profiles.map((p) => p.uri), baseline.map((p) => p.uri));
    for (final (index, p) in profiles.indexed) {
      expect(p.sni, 'private-${index + 1}.invalid');
      expect(
        Uri.parse(p.uri).queryParameters['type'],
        index.isEven ? 'tcp' : 'xhttp',
      );
    }
  });

  test('Rejects record 3 atomically with a fixed, safe reason', () {
    const cases = <(Map<String, dynamic>, String)>[
      (
        {
          'inbounds': [
            {'tag': 'private'},
          ],
        },
        'входящих подключений',
      ),
      ({'inbounds': null}, 'входящих подключений'),
      (
        {
          'routing': {
            'rules': [
              {'outboundTag': 'direct'},
            ],
          },
        },
        'маршрутизации',
      ),
      (
        {
          'routing': {'rules': [], 'domainStrategy': 'AsIs'},
        },
        'маршрутизации',
      ),
      (
        {
          'routing': {'rules': [], 'private': []},
        },
        'маршрутизации',
      ),
      (
        {
          'routing': {'rules': [], 'Rules': []},
        },
        'маршрутизации',
      ),
      (
        {
          'routing': {'rules': null},
        },
        'маршрутизации',
      ),
      ({'routing': {}}, 'маршрутизации'),
      ({..._empty, 'DNS': {}}, 'DNS'),
      ({..._empty, 'policy': {}}, 'политику'),
      ({..._empty, 'private': 'private'}, 'верхнего уровня'),
      ({..._empty, 'Inbounds': []}, 'верхнего уровня'),
    ];
    for (final (fields, reason) in cases) {
      try {
        parseSubscription(_body(fields));
        fail('Expected rejection for $reason');
      } on FormatException catch (error) {
        expect(error.source, isNull);
        for (final message in [error.message, safeXrayFailure(error.message)]) {
          expect(message, contains('3 из 188'));
          expect(message, contains(reason));
          expect(message, isNot(contains('private')));
          expect(message, isNot(contains(_id)));
        }
        expect(
          safeXrayFailure('${error.message} private'),
          'JSON-профиль 3 из 188 несовместим с Velum.',
        );
      }
    }
  });
}
