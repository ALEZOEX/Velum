import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:velum/imports.dart';
import 'package:velum/mobile_profile_info.dart';
import 'package:velum/models.dart';

const _id = '00000000-0000-4000-8000-000000000001';
const _key = 'AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA';

Profile _import({
  String address = 'edge.invalid',
  String? sni,
  String? host,
  bool reality = false,
}) {
  final security = reality ? 'reality' : 'tls';
  return parseSubscription(
    jsonEncode({
      'protocol': 'vless',
      'remarks': 'Profile',
      'settings': {'address': address, 'port': 8443, 'id': _id},
      'streamSettings': {
        'network': host == null ? 'tcp' : 'xhttp',
        'security': security,
        '${security}Settings': {
          'serverName': ?sni,
          if (reality) 'password': _key,
        },
        if (host != null)
          'xhttpSettings': {
            'host': host,
            'path': '/secret-path?password=hidden',
          },
      },
    }),
  ).profiles.single;
}

Future<void> _open(WidgetTester t, Profile profile) async {
  t.view.devicePixelRatio = 1;
  t.view.physicalSize = const Size(320, 540);
  addTearDown(t.view.reset);
  await t.pumpWidget(
    MaterialApp(
      builder: (context, child) => MediaQuery(
        data: MediaQuery.of(context).copyWith(textScaler: TextScaler.linear(2)),
        child: child!,
      ),
      home: Scaffold(
        body: Builder(
          builder: (context) => TextButton(
            onPressed: () => showProfileInfo(context, profile),
            child: const Text('Открыть'),
          ),
        ),
      ),
    ),
  );
  await t.tap(find.text('Открыть'));
  await t.pumpAndSettle();
  expect(t.takeException(), isNull);
}

void main() {
  testWidgets('XHTTP shows distinct authority and copies only the full SNI', (
    t,
  ) async {
    final sni = '${'longlabel.' * 18}invalid';
    final writes = <Object?>[];
    final messenger = t.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.setData') writes.add(call.arguments);
      return null;
    });
    addTearDown(
      () => messenger.setMockMethodCallHandler(SystemChannels.platform, null),
    );
    await _open(t, _import(sni: sni, host: 'cdn.invalid:9443', reality: true));
    expect(find.text('edge.invalid:8443'), findsOneWidget);
    expect(find.text('cdn.invalid:9443'), findsOneWidget);
    expect(find.text(sni), findsOneWidget);
    for (final secret in [_id, _key, 'vless://', 'secret-path', 'hidden']) {
      expect(find.textContaining(secret), findsNothing);
    }
    final copy = find.byTooltip('Скопировать SNI');
    await t.ensureVisible(copy);
    await t.pumpAndSettle();
    await t.tap(copy);
    await t.pumpAndSettle();
    expect(writes, [
      {'text': sni},
    ]);
    expect(t.takeException(), isNull);
  });

  for (final host in [null, 'cdn.invalid']) {
    testWidgets('TLS with Host=$host uses server domain for omitted SNI', (
      t,
    ) async {
      await _open(t, _import(host: host));
      expect(find.text('SNI из адреса сервера'), findsOneWidget);
      expect(find.text('edge.invalid'), findsOneWidget);
      expect(
        find.text('Host / :authority'),
        host == null ? findsNothing : findsOneWidget,
      );
    });
  }

  testWidgets('IP endpoint alone is not advertised as SNI', (t) async {
    await _open(t, _import(address: '192.0.2.1'));
    expect(find.text('SNI из адреса сервера'), findsNothing);
    expect(find.byTooltip('Скопировать SNI'), findsNothing);
  });

  testWidgets('empty XHTTP host uses TLS identity', (t) async {
    await _open(t, _import(host: '', sni: 'front.invalid'));
    expect(find.text('Из настроек TLS · front.invalid'), findsOneWidget);
  });

  for (final (kind, host) in [
    ('userinfo', 'user:hidden@cdn.invalid'),
    ('path', 'cdn.invalid/hidden'),
    ('UUID', '$_id.invalid'),
    ('port', 'cdn.invalid:65536'),
    ('Reality password', '$_key.invalid'),
  ]) {
    testWidgets('unsafe XHTTP authority is hidden ($kind)', (t) async {
      await _open(t, _import(host: host, sni: 'front.invalid', reality: true));
      expect(find.textContaining(host), findsNothing);
      expect(find.text('Host скрыт'), findsOneWidget);
    });
  }

  testWidgets('conflicting TLS names never infer SNI from endpoint', (t) async {
    await _open(
      t,
      parseProfile(
        'vless://$_id@edge.invalid:443?security=tls&sni=a.invalid&serverName=b.invalid',
      ),
    );
    expect(find.text('SNI из адреса сервера'), findsNothing);
    expect(find.byTooltip('Скопировать SNI'), findsNothing);
  });
}
