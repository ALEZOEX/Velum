import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:qr_flutter/qr_flutter.dart';
import 'package:velum/arena_inspector.dart';
import 'package:velum/client.dart';
import 'package:velum/imports.dart';

const _uuid = '00000000-0000-4000-8000-000000000001';
const _link = 'vless://$_uuid@origin.invalid:443?security=tls';
const _qr = 'Показать QR и ссылку';
const _json = 'Показать JSON';

class _Client extends VelumClient {
  void replace(Profile? profile) {
    profiles.clear();
    if (profile != null) profiles.add(profile);
    notifyListeners();
  }
}

Future<_Client> _open(WidgetTester t, String raw) async {
  final client = _Client()..profiles.add(parseProfile(raw));
  addTearDown(client.dispose);
  t.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
  await t.pumpWidget(
    MaterialApp(
      home: Scaffold(
        body: ArenaInspector(
          client: client,
          index: 0,
          onAction: (_) => fail('Unexpected action'),
        ),
      ),
    ),
  );
  await t.pumpAndSettle();
  return client;
}

Future<void> _tap(WidgetTester t, String label) async {
  final target = find.text(label);
  await t.ensureVisible(target);
  await t.pumpAndSettle();
  await t.tap(target);
  await t.pumpAndSettle();
}

void main() {
  testWidgets('SNI, Host and endpoint are independent at 320px and 200%', (
    t,
  ) async {
    t.view.devicePixelRatio = 1;
    t.view.physicalSize = const Size(320, 480);
    addTearDown(t.view.reset);
    t.platformDispatcher.textScaleFactorTestValue = 2;
    addTearDown(t.platformDispatcher.clearTextScaleFactorTestValue);
    final front = '${'longlabel.' * 18}invalid';
    await _open(
      t,
      'vless://$_uuid@[2001:db8::1]:443?security=reality&type=splithttp&server_name=$front&host=route.invalid:8443&pbk=publicMarker&sid=secretMarker&path=%2FpathMarker#secretMarker',
    );
    expect(find.byType(QrImageView), findsNothing);
    final secret = RegExp('$_uuid|Marker|vless://|security=');
    for (final value in [
      'VLESS · XHTTP · REALITY',
      '[2001:db8::1]:443',
      'SNI из профиля',
      front,
      'Host / :authority',
      'route.invalid:8443',
      _qr,
      _json,
    ]) {
      final target = find.text(value);
      await t.ensureVisible(target);
      await t.pumpAndSettle();
      expect(find.textContaining(secret, findRichText: true), findsNothing);
      expect(
        t.getSemantics(target).owner!.rootSemanticsNode!.toStringDeep(),
        isNot(matches(secret)),
      );
      expect(t.takeException(), isNull);
    }
    await _tap(t, _qr);
    expect(find.byType(QrImageView), findsOneWidget);
    expect(t.takeException(), isNull);
  });

  final vmess = base64Encode(
    utf8.encode(
      jsonEncode({
        'id': _uuid,
        'ps': _uuid,
        'port': '8443',
        'add': 'edge.invalid',
        'peer': 'front.invalid',
        'net': 'ws',
        'host': 'route.invalid',
        'tls': 'tls',
      }),
    ),
  );
  for (final (link, transport, label, name) in [
    (
      '$_link&type=tcp&host=route.invalid#West',
      'VLESS · TCP · TLS',
      'SNI из адреса сервера',
      'origin.invalid',
    ),
    (
      '$_link&type=xhttp&host=route.invalid&sni=first.invalid&serverName=other.invalid',
      'VLESS · XHTTP · TLS',
      'SNI',
      'Не задано или некорректно',
    ),
    ('vmess://$vmess', 'VMESS · WS · TLS', 'SNI из профиля', 'front.invalid'),
    (
      'trojan://fake@edge.invalid:443?peer=192.0.2.1',
      'TROJAN · TCP · TLS',
      'IP-адрес для TLS',
      '192.0.2.1',
    ),
    (
      'vless://$_uuid@edge.invalid:443?sni=unused.invalid',
      'VLESS · TCP',
      'SNI',
      'TLS выключен',
    ),
  ]) {
    testWidgets('$transport uses $label', (t) async {
      await _open(t, link);
      for (final value in [transport, label, name]) {
        expect(find.text(value), findsOneWidget);
      }
      expect(
        find.text('route.invalid'),
        transport.contains('TCP') ? findsNothing : findsOneWidget,
      );
      expect(
        find.textContaining(
          RegExp('$_uuid|unused.invalid|first.invalid|other.invalid'),
          findRichText: true,
        ),
        findsNothing,
      );
    });
  }

  testWidgets('credentials cannot be reflected through summary fields', (
    t,
  ) async {
    await _open(
      t,
      'trojan://secretMarker@secretMarker.invalid:443?type=ws&sni=secretMarker.invalid&host=secretMarker.invalid#secretMarker',
    );
    expect(find.textContaining('marker', findRichText: true), findsNothing);
    expect(find.textContaining('Marker', findRichText: true), findsNothing);
  });

  testWidgets('reveal, copy and conceal each format independently', (t) async {
    final client = await _open(t, _link);
    final messenger = t.binding.defaultBinaryMessenger;
    final copies = <String>[];
    messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.setData') {
        copies.add(call.arguments['text'] as String);
      }
      return null;
    });
    addTearDown(
      () => messenger.setMockMethodCallHandler(SystemChannels.platform, null),
    );
    await t.tap(find.byTooltip('Скопировать SNI'));
    await t.pumpAndSettle();
    expect(copies.single, 'origin.invalid');
    copies.clear();
    expect(find.byType(QrImageView), findsNothing);
    for (final (button, copy, source) in [
      (_qr, 'Копировать ссылку', _link),
      (
        _json,
        'Копировать JSON',
        const JsonEncoder.withIndent('  ')
            .convert(client.profiles.single.toJson()),
      ),
    ]) {
      await _tap(t, button);
      expect(
        find.byType(QrImageView),
        button == _qr ? findsOneWidget : findsNothing,
      );
      expect(find.text(source), findsOneWidget);
      await t.ensureVisible(find.text(copy));
      await t.pumpAndSettle();
      expect(
        t
            .getSemantics(find.text(copy))
            .owner!
            .rootSemanticsNode!
            .toStringDeep(),
        isNot(contains(_uuid)),
      );
      await _tap(t, copy);
      expect(copies.single, source);
      copies.clear();
      await _tap(t, 'Скрыть данные доступа');
      expect(find.textContaining(_uuid, findRichText: true), findsNothing);
      expect(find.byType(QrImageView), findsNothing);
    }
  });

  testWidgets('oversized links remain copyable without rendering a QR code', (
    t,
  ) async {
    await _open(t, '$_link&type=xhttp&path=%2F${'a' * 3100}');
    await _tap(t, _qr);
    expect(find.byType(QrImageView), findsNothing);
    expect(find.text('Копировать ссылку'), findsOneWidget);
    expect(find.text('Ссылка слишком длинная для QR-кода.'), findsOneWidget);
    expect(t.takeException(), isNull);
  });

  testWidgets('focus loss, refresh, replacement and deletion remove secrets', (
    t,
  ) async {
    final client = await _open(t, _link);
    final p = client.profiles.single;
    await _tap(t, _qr);
    t.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    t.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await t.pumpAndSettle();
    expect(find.byType(QrImageView), findsNothing);
    await _tap(t, _json);
    client.replace(p.copyWith(favorite: true));
    await t.pumpAndSettle();
    expect(find.textContaining(_uuid, findRichText: true), findsNothing);
    await _tap(t, _qr);
    client.replace(p.copyWith(uri: '$_link&sni=other.invalid'));
    await t.pumpAndSettle();
    expect(find.byType(QrImageView), findsNothing);
    expect(find.text(_qr), findsNothing);
    client.replace(null);
    await t.pumpAndSettle();
    expect(find.text('Закрыть'), findsOneWidget);
    expect(t.takeException(), isNull);
  });
}
