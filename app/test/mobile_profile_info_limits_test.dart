import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:velum/imports.dart';
import 'package:velum/mobile_profile_info.dart';

void main() {
  const uuid = '00000000-0000-4000-8000-000000000001';
  final sni = '${'front.' * 30}invalid';
  final host = '${'route.' * 30}invalid:8443';
  for (final (query, transport, user, title) in [
    (
      'type=tcp&security=reality&pbk=publicMarker',
      'VLESS · TCP · REALITY',
      uuid,
      'Edge $uuid',
    ),
    (
      'type=xhttp&security=tls&host=$host',
      'VLESS · XHTTP · TLS',
      'userMarker',
      'Edge userMarker',
    ),
    (
      'type=tcp&security=reality',
      'VLESS · TCP · REALITY',
      uuid,
      'Edge /pathMarker',
    ),
    (
      'type=xhttp&security=tls&host=$host',
      'VLESS · XHTTP · TLS',
      uuid,
      'Edge privateMarker',
    ),
  ]) {
    testWidgets('320dp at 200% keeps $transport readable and filters $title', (
      t,
    ) async {
      t.view.devicePixelRatio = 1;
      t.view.physicalSize = const Size(320, 540);
      addTearDown(t.view.reset);
      final profile = parseProfile(
        'vless://$user@edge.invalid:443?$query&sni=$sni&path=%2FpathMarker&privateKey=privateMarker#${Uri.encodeComponent(title)}',
      );
      await t.pumpWidget(
        MaterialApp(
          builder: (context, child) => MediaQuery(
            data: MediaQuery.of(context)
                .copyWith(textScaler: TextScaler.linear(2)),
            child: child!,
          ),
          home: Scaffold(
            body: Builder(
              builder: (context) => TextButton(
                onPressed: () => showProfileInfo(context, profile),
                child: const Text('Open'),
              ),
            ),
          ),
        ),
      );
      await t.tap(find.text('Open'));
      await t.pumpAndSettle();
      final forbidden = RegExp('$uuid|Marker|vless://|security=');
      for (final value in [
        transport,
        'edge.invalid:443',
        sni,
        if (query.contains('xhttp')) host,
        'Готово',
      ]) {
        final field = find.text(value);
        await t.ensureVisible(field);
        await t.pumpAndSettle();
        expect(field.hitTestable(), findsOneWidget);
        expect(
          find.textContaining(forbidden, findRichText: true),
          findsNothing,
        );
        expect(
          t.getSemantics(field).owner!.rootSemanticsNode!.toStringDeep(),
          isNot(matches(forbidden)),
        );
        expect(t.takeException(), isNull);
      }
      await t.tap(find.text('Готово'));
      await t.pumpAndSettle();
      expect(find.text('Open'), findsOneWidget);
    });
  }
}
