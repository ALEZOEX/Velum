import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:velum/imports.dart';

const _sni = 'front.invalid';
const _service = 'svc+name%2F';
const _id = '00000000-0000-4000-8000-000000000001';

Map<String, dynamic> _node(String type) => {
  'protocol': 'vless',
  'tag': type,
  'settings': {
    'packetEncoding': 'xudp',
    'vnext': [
      {
        'address': 'origin.invalid',
        'port': 443,
        'users': [
          {'id': _id, 'encryption': 'none'},
        ],
      },
    ],
  },
  'streamSettings': {
    'security': 'tls',
    'network': type,
    'tlsSettings': <String, dynamic>{'serverName': _sni},
    'sockopt': <String, dynamic>{
      'tcpKeepAliveIdle': 30,
      'tcpKeepAliveInterval': 15,
    },
    if (type == 'grpc')
      'grpcSettings': <String, dynamic>{
        'authority': _sni,
        'multiMode': false,
        'serviceName': _service,
      },
    if (type == 'xhttp')
      'xhttpSettings': {
        'path': '/edge?a=%2F',
        'host': 'cdn.invalid',
        'extra': <String, dynamic>{
          'xPaddingBytes': '100-1000',
          'xmux': <String, dynamic>{
            'hKeepAlivePeriod': 25,
            'hMaxReusableSecs': '3600-7200',
            'maxConnections': 4,
          },
        },
      },
  },
};

Map<String, String> _query(Map<String, dynamic> node) {
  final parsed = parseSubscription(jsonEncode(node), fullXray: true);
  return Uri.parse(parsed.profiles.single.uri).queryParameters;
}

void _reject(Map<String, dynamic> node) {
  final body = jsonEncode([_node('tcp'), node]);
  expect(
    () => parseSubscription(body, fullXray: true),
    throwsA(
      isA<FormatException>().having(
        (e) => e.message,
        'redacted error',
        allOf(contains('2 из 2'), isNot(contains(_service))),
      ),
    ),
  );
}

void main() {
  test('full Xray retains all transport options and distinct auto members', () {
    final noMax = _node('xhttp')..['tag'] = 'xhttp2';
    noMax['streamSettings']['xhttpSettings']['extra']['xmux'].remove(
      'maxConnections',
    );
    final body = jsonEncode({
      'routing': {
        'balancers': [
          {
            'selector': ['xhttp', 'grpc', 'tcp'],
          },
        ],
      },
      'outbounds': [_node('tcp'), _node('grpc'), _node('xhttp'), noMax],
    });
    final parsed = parseSubscription(body, fullXray: true);
    expect(parsed.profiles, hasLength(4));
    for (final p in parsed.profiles) {
      final type = p.name == 'xhttp2' ? 'xhttp' : p.name;
      expect(Uri.parse(p.uri).queryParameters, {
        'type': type,
        'sni': _sni,
        'encryption': 'none',
        'security': 'tls',
        'packetEncoding': 'xudp',
        'tcpKeepAliveIdle': '30',
        'tcpKeepAliveInterval': '15',
        if (type == 'grpc') 'serviceName': _service,
        if (type == 'xhttp') ...{
          'path': '/edge?a=%2F',
          'host': 'cdn.invalid',
          'xPaddingBytes': '100-1000',
          'xmuxHKeepAlivePeriod': '25',
          'xmuxHMaxReusableSecs': '3600-7200',
          if (p.name != 'xhttp2') 'xmuxMaxConnections': '4',
        },
      });
    }
  });

  test('flat VLESS settings retain Reality credentials with gRPC', () {
    final node = _node('grpc');
    node['settings'] = {
      'address': 'origin.invalid',
      'port': 443,
      'id': _id,
      'packetEncoding': 'xudp',
    };
    final stream = node['streamSettings'];
    stream.remove('tlsSettings');
    stream['security'] = 'reality';
    stream['realitySettings'] = {
      'serverName': _sni,
      'publicKey': 'A' * 43,
      'shortId': '0102',
      'fingerprint': 'chrome',
    };
    final query = _query(node);
    expect(query['pbk'], 'A' * 43);
    expect(query['sid'], '0102');
    expect(query['serviceName'], _service);
    expect(query['sni'], _sni);
    expect(query['packetEncoding'], 'xudp');
  });

  test('gRPC options retain exact values and never override authority', () {
    final node = _node('grpc');
    final options = node['streamSettings']['grpcSettings'];
    options.addAll(<String, dynamic>{
      'idle_timeout': 300,
      'health_check_timeout': 20,
      'permit_without_stream': true,
      'initial_windows_size': 35538,
    });
    expect(() => parseSubscription(jsonEncode(node)), throwsFormatException);
    final query = _query(node);
    expect(query['grpcIdleTimeout'], '300');
    expect(query['grpcHealthCheckTimeout'], '20');
    expect(query['grpcPermitWithoutStream'], 'true');
    expect(query['grpcInitialWindowsSize'], '35538');
    expect(query['sni'], _sni);
    expect(query['serviceName'], _service);
    options['permit_without_stream'] = false;
    expect(_query(node)['grpcPermitWithoutStream'], 'false');
    options['authority'] = 'another.invalid';
    _reject(node);
  });

  test('gRPC rejects wrong types, out-of-range numbers and aliases', () {
    final node = _node('grpc');
    final options = node['streamSettings']['grpcSettings'];
    for (final (name, limit) in [
      ('idle_timeout', 3600),
      ('health_check_timeout', 3600),
      ('initial_windows_size', 16777216),
    ]) {
      for (final value in [null, '1', 1.0, false, 0, -1, limit + 1]) {
        options[name] = value;
        _reject(node);
      }
      for (final value in [1, limit]) {
        options[name] = value;
        _query(node);
      }
    }
    for (final value in [null, 'true', 1, 0]) {
      options['permit_without_stream'] = value;
      _reject(node);
    }
    options.remove('permit_without_stream');
    options['IDLE_TIMEOUT'] = 1;
    _reject(node);
    options.remove('IDLE_TIMEOUT');
    options['initial_window_size'] = 1;
    _reject(node);
  });

  test('ordinary import rejects each extension independently', () {
    for (final type in ['tcp', 'grpc', 'xhttp']) {
      final node = _node(type);
      node['settings'].remove('packetEncoding');
      expect(() => parseSubscription(jsonEncode(node)), throwsFormatException);
      node['streamSettings'].remove('sockopt');
      if (type == 'tcp') node['settings']['packetEncoding'] = 'xudp';
      expect(() => parseSubscription(jsonEncode(node)), throwsFormatException);
      expect(_query(node)['type'], type);
    }
  });

  test('full mode validates integer types and inclusive bounds', () {
    final node = _node('xhttp');
    final stream = node['streamSettings'];
    final extra = stream['xhttpSettings']['extra'];
    for (final (map, field, limit) in [
      (stream['sockopt'], 'tcpKeepAliveIdle', 3600),
      (stream['sockopt'], 'tcpKeepAliveInterval', 3600),
      (extra['xmux'], 'hKeepAlivePeriod', 3600),
      (extra['xmux'], 'maxConnections', 16),
    ]) {
      for (final value in [0, -1, 1.0, '1', null, limit + 1]) {
        map[field] = value;
        _reject(node);
      }
      for (final value in [1, limit]) {
        map[field] = value;
        _query(node);
      }
    }
    for (final (map, field, limit) in [
      (extra, 'xPaddingBytes', 4096),
      (extra['xmux'], 'hMaxReusableSecs', 86400),
    ]) {
      for (final value in [
        '0-1',
        '1-02',
        '01-1',
        '2-1',
        '1-2 ',
        '1-${limit + 1}',
        1,
        null,
      ]) {
        map[field] = value;
        _reject(node);
      }
      for (final value in ['1-1', '1-$limit']) {
        map[field] = value;
        _query(node);
      }
    }
  });

  test('reject unsafe, conflicting and unsupported fields atomically', () {
    for (final node in [
      _node('tcp')..['settings']['packetEncoding'] = 'packet',
      _node('tcp')..['settings']['PacketEncoding'] = 'xudp',
      _node('tcp')..['streamSettings']['sockopt']['dialerProxy'] = 'chain',
      _node('tcp')..['streamSettings']['sockopt'].remove('tcpKeepAliveIdle'),
      _node('grpc')..['streamSettings']['tlsSettings']['allowInsecure'] = true,
      _node('grpc')..['streamSettings']['grpcSettings']['multiMode'] = true,
      _node('grpc')
        ..['streamSettings']['grpcSettings']['authority'] = 'other.invalid',
      _node('grpc')..['streamSettings'].remove('grpcSettings'),
      _node('grpc')..['streamSettings']['network'] = 'tcp',
      for (final value in ['', ' ', '\u0000', '\ud800', 'ю' * 128])
        _node('grpc')
          ..['streamSettings']['grpcSettings']['serviceName'] = value,
      _node('xhttp')
        ..['streamSettings']['xhttpSettings']['extra']['downloadSettings'] = {},
      _node('xhttp')
        ..['streamSettings']['xhttpSettings']['extra']['xmux']['foo'] = 1,
      _node('xhttp')
        ..['streamSettings']['xhttpSettings']['extra']['xmux']['MaxConnections'] =
            1,
    ]) {
      _reject(node);
    }
  });
}
