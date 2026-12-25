import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:velum/imports.dart';
import 'package:velum/models.dart';

const _server = {
  'id': '00000000-0000-4000-8000-000000000001',
  'remarks': 'Север 🇫🇮 +%20 #1 @/A',
  'server': '2001:db8::1',
  'server_port': 8388,
  'method': 'chacha20-ietf-poly1305',
  'password': ' test:@?#%20+//Ю ',
};
final _second = {..._server, 'id': '00000000-0000-4000-8000-000000000002'};
String _feed(List<Object?> rows) => jsonEncode({'version': 1, 'servers': rows});

void main() {
  test('SIP008 preserves URI delimiters in labels and passwords', () {
    final parsed = parseSubscription(_feed([_server]), subscriptionId: 'test');
    final profile = parsed.profiles.single;
    expect(parsed.format, SubscriptionFormat.sip008);
    expect(profile.name, _server['remarks']);
    expect(profile.server, '2001:db8::1');
    expect(profile.port, 8388);
    expect(profile.subscriptionId, 'test');
    final uri = Uri.parse(profile.uri);
    expect(uri.scheme, 'ss');
    expect(uri.hasQuery, isFalse);
    expect(uri.path, isEmpty);
    expect(
      utf8.decode(base64Url.decode(base64Url.normalize(uri.userInfo))),
      '${_server['method']}:${_server['password']}',
    );
  });

  test(
    'Names, fallback, feed identity, metrics and duplicates survive Base64',
    () {
      final raw = jsonEncode({
        'version': 1,
        'bytes_used': 5,
        'bytes_remaining': 0,
        'servers': [
          _server,
          {..._second, 'remarks': 'East', 'plugin': '', 'plugin_opts': ''},
          {..._server, 'id': '00000000-0000-4000-8000-000000000003'},
          {
            ..._server,
            'id': '00000000-0000-4000-8000-000000000004',
            'server': 'host.invalid',
            'remarks': '',
          },
        ],
      });
      final parsed = parseSubscription(base64.encode(utf8.encode(raw)));
      expect(parsed.format, SubscriptionFormat.encodedSip008);
      expect(parsed.received, 4);
      expect(parsed.profiles.map((p) => p.name), [
        _server['remarks'],
        'East',
        'host.invalid',
      ]);
      expect(parsed.profiles.map((p) => p.id).toSet(), hasLength(3));
      expect(parsed.profiles.every((p) => p.subscriptionId == null), isTrue);
    },
  );

  test('The server limit applies before deduplication', () {
    final rows = List.generate(
      maxProfiles + 1,
      (i) => {
        ..._server,
        'id': '00000000-0000-4000-8000-${i.toString().padLeft(12, '0')}',
        'server': '192.0.2.1',
      },
    );
    expect(() => parseSubscription(_feed(rows)), throwsFormatException);
    final result = parseSubscription(_feed(rows..removeLast()));
    expect(result.received, maxProfiles);
    expect(result.profiles.single.server, '192.0.2.1');
  });

  test('AEAD-2022 uses SIP002 escaped credentials including identity keys', () {
    for (final (method, count, size) in [
      ('2022-blake3-aes-128-gcm', 2, 16),
      ('2022-blake3-aes-256-gcm', 1, 32),
      ('2022-blake3-chacha20-poly1305', 1, 32),
    ]) {
      final keys = List.generate(
        count,
        (i) => base64.encode(List.filled(size, 254 + i)),
      ).join(':');
      final profile = parseSubscriptionBody(
        _feed([
          {
            ..._server,
            'server': '[2001:db8::1]',
            'method': method,
            'password': keys,
          },
        ]),
      ).single;
      final uri = Uri.parse(profile.uri);
      expect(uri.host, '2001:db8::1');
      expect(uri.userInfo, '$method:${Uri.encodeComponent(keys)}');
      expect(Uri.decodeComponent(uri.userInfo), '$method:$keys');
      expect(uri.path, isEmpty);
    }
  });

  test(
    'Unsupported or malformed entries abort the feed without exposing data',
    () {
      final key = base64.encode(List.filled(32, 255));
      for (final overrides in <Map<String, Object?>>[
        {'id': _server['id']},
        {'id': 'not-a-uuid'},
        {'server': 'host.invalid:9999'},
        {'server': 'evil@host.invalid'},
        {'server': 'host.invalid#fragment'},
        {'server': 'host.invalid/plugin'},
        {'server': 'host.invalid?plugin=x'},
        {'server': 'host%2einvalid'},
        {'server': 'fe80::1%eth0'},
        {'server': '[host.invalid]'},
        {'server': '2001:db8::1::2'},
        {'server': '192.0.2.999'},
        {'server_port': 0},
        {'server_port': 65536},
        {'server_port': '8388'},
        {'server_port': 8388.5},
        {'method': 'aes-256-cfb'},
        {'method': 'none'},
        {'method': 'unknown'},
        {'method': '2022-blake3-aes-128-gcm', 'password': key},
        {'method': '2022-blake3-aes-256-gcm', 'password': '$key:not-base64'},
        {'method': '2022-blake3-chacha20-poly1305', 'password': '$key:$key'},
        {'plugin': 'obfs-local'},
        {'plugin': null},
        {'plugin_opts': 'mode=websocket'},
        {'network': 'tcp'},
        {'password': ''},
        {'password': 'x' * 16385},
        {'password': 'x\u0000y'},
        {'password': 'x\ud800y'},
        {'remarks': 'line\nbreak'},
        {'remarks': 'x' * 201},
      ]) {
        expect(
          () => parseSubscription(
            _feed([
              _server,
              {..._second, ...overrides},
            ]),
          ),
          throwsA(
            isA<FormatException>().having(
              (error) => error.toString(),
              'redacted error',
              allOf(
                contains('2 из 2'),
                isNot(contains(_server['id'] as String)),
                isNot(contains('test:@')),
                isNot(contains('2001:db8')),
                isNot(contains(key)),
                isNot(contains('not-base64')),
              ),
            ),
          ),
        );
      }
    },
  );

  test(
    'Rejects unknown fields, missing values, wrong types and duplicate keys',
    () {
      final root = {
        'version': 1,
        'servers': [_server],
      };
      final raw = jsonEncode(root);
      for (final invalid in [
        jsonEncode({...root, 'version': 2}),
        jsonEncode({...root, 'version': 1.0}),
        jsonEncode({...root, 'bytes_remaining': 100}),
        jsonEncode({...root, 'bytes_used': -1}),
        jsonEncode({...root, 'servers': _server}),
        jsonEncode({...root, 'routing': {}}),
        jsonEncode({...root, 'outbounds': []}),
        jsonEncode([root]),
        _feed([null]),
        _feed([]),
        for (final field in _server.keys)
          _feed([
            {..._server}..remove(field),
          ]),
        raw.replaceFirst('"version":', '"version":2,"version":'),
        raw.replaceFirst('"method":', r'"method":"none","metho\u0064":'),
        raw.replaceFirst('"server":', r'"plugin":"x","plugin":"","server":'),
      ]) {
        expect(() => parseSubscription(invalid), throwsFormatException);
      }
    },
  );
}
