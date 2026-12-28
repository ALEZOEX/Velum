import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:qr_flutter/qr_flutter.dart';
import 'package:velum/client.dart';
import 'package:velum/mobile_profile_qr.dart';

void main() {
  testWidgets(
    'a QR press must start and finish in the same foreground session',
    (tester) async {
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      const profile = Profile('trojan://synthetic@192.0.2.1:443', 'Test');
      final client = VelumClient.android(
        directory: Directory('unused'),
        request: (_, _) => fail('Unexpected platform call'),
      )..profiles.add(profile);
      addTearDown(client.dispose);
      await tester.pumpWidget(
        MaterialApp(
          home: MobileProfileQr(client: client, profile: profile),
        ),
      );
      final show = find.text('Показать');
      final press = await tester.startGesture(tester.getCenter(show));
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await press.up();
      await tester.pumpAndSettle();
      expect(find.byType(QrImageView), findsNothing);

      await tester.tap(show);
      await tester.pumpAndSettle();
      expect(find.byType(QrImageView), findsOneWidget);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pumpAndSettle();
      expect(find.byType(QrImageView, skipOffstage: false), findsNothing);
      expect(show, findsOneWidget);
    },
  );
}
