import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:velum/imports.dart';
import 'package:velum/mobile_profile_info.dart';

void main() {
  test('missing or conflicting SNI never falls back to HTTP Host', () {
    for (final query in [
      '',
      '&sni=one.invalid&serverName=three.invalid',
      '&sni=https%3A%2F%2Fhidden.invalid',
    ]) {
      final profile = parseProfile(
        'trojan://synthetic@edge.invalid:443?type=ws&host=unused.invalid$query',
      );
      expect(profile.sni, isEmpty);
      expect(mobileTransport(profile, details: true), 'TROJAN · WS · TLS');
    }
  });

  testWidgets('full endpoint and SNI remain selectable on a small screen', (
    t,
  ) async {
    t.view.devicePixelRatio = 1;
    t.view.physicalSize = const Size(320, 540);
    addTearDown(t.view.reset);
    final front = '${'longlabel.' * 18}invalid';
    final vmess = base64Encode(
      utf8.encode(
        jsonEncode({
          'add': 'edge.invalid',
          'port': 8443,
          'id': '00000000-0000-4000-8000-000000000001',
          'net': 'grpc',
          'tls': 'tls',
          'peer': 'second.invalid',
          'ps': 'PrivateKey=hidden-key',
        }),
      ),
    );
    final profiles = [
      parseProfile(
        'vless://hidden-user@[2001:db8::1]:443?security=reality&type=xhttp&sni=$front&host=cdn.invalid#https%3A%2F%2Fhidden.invalid',
      ),
      parseProfile('vmess://$vmess'),
    ];
    await t.pumpWidget(
      MaterialApp(
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(context)
              .copyWith(textScaler: TextScaler.linear(1.5)),
          child: child!,
        ),
        home: Scaffold(
          body: Builder(
            builder: (context) => Column(
              children: [
                for (final p in profiles)
                  TextButton(
                    onPressed: () => showProfileInfo(context, p),
                    child: Text(p.protocol),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
    for (final (protocol, transport, endpoint, sni) in [
      ('VLESS', 'VLESS · XHTTP · REALITY', '[2001:db8::1]:443', front),
      ('VMESS', 'VMESS · gRPC · TLS', 'edge.invalid:8443', 'second.invalid'),
    ]) {
      await t.tap(find.text(protocol));
      await t.pumpAndSettle();
      expect(find.textContaining('hidden'), findsNothing);
      expect(
        find.text('cdn.invalid'),
        protocol == 'VLESS' ? findsOneWidget : findsNothing,
      );
      for (final value in [transport, endpoint, sni]) {
        final field = find.byWidgetPredicate(
          (w) => w is SelectableText && w.data == value,
        );
        expect(t.widget<SelectableText>(field).maxLines, isNull);
        await t.ensureVisible(field);
        await t.pumpAndSettle();
        expect(t.getSize(field).width, lessThanOrEqualTo(280));
      }
      await t.ensureVisible(find.text('Готово'));
      await t.pumpAndSettle();
      await t.tap(find.text('Готово'));
      await t.pumpAndSettle();
      expect(t.takeException(), isNull);
    }
  });
}
