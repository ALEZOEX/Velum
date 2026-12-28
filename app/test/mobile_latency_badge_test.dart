import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:velum/client.dart';
import 'package:velum/imports.dart';
import 'package:velum/mobile_latency.dart';
import 'package:velum/mobile_probes.dart';

class _Socket extends Fake implements Socket {
  @override
  void destroy() {}
}

void main() {
  test('compact TCP times preserve submillisecond precision', () {
    expect(const MobileTcpMeasurement(0).compact, '<1 мс');
    expect(const MobileTcpMeasurement(1234).compact, '1234 мс');
  });

  testWidgets('only measured endpoints expose latency and preserve row tap', (
    tester,
  ) async {
    final client = VelumClient.android(
      directory: Directory('unused'),
      request: (_, _) => throw StateError('Unexpected platform request'),
    )..state = 'disconnected';
    addTearDown(client.dispose);
    final server = parseProfile('trojan://synthetic@a.invalid:443#Alpha');
    final udp = parseProfile('hy2://fake@a.invalid:443#Gamma');
    client.profiles.addAll([server, udp]);
    var calls = 0;
    final probes = MobileProbes(client, connect: (_, _) async {
      if (++calls > 1) throw const SocketException('private failure');
      return ConnectionTask.fromSocket(Future<Socket>.value(_Socket()), () {});
    });
    addTearDown(probes.dispose);
    var tapped = false;
    Future<void> mount() => tester.pumpWidget(
      MaterialApp(
        home: Material(
          child: ListTile(
            title: const Text('Alpha'),
            subtitle: const Text('SNI'),
            onTap: () => tapped = true,
            trailing: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                MobileLatency(client: client, profile: server),
                MobileLatency(client: client, profile: udp),
              ],
            ),
          ),
        ),
      ),
    );

    await mount();
    expect(find.byType(Tooltip), findsNothing);
    expect(calls, 0);
    await probes.start(client.profiles);
    await mount();
    expect(find.textContaining(RegExp(r'^<?[0-9]+ мс$')), findsOneWidget);
    final label = MobileProbes.lastLabel(client, server)!;
    expect(find.bySemanticsLabel(label), findsOneWidget);
    expect(find.byTooltip(label), findsOneWidget);
    expect(tester.getSize(find.byType(MobileLatency).first).width, lessThanOrEqualTo(80));
    await tester.tap(find.text('Alpha'));
    expect(tapped, isTrue);

    await probes.start(client.profiles);
    await mount();
    expect(find.text('н/д'), findsOneWidget);
    expect(find.byTooltip('Последний замер TCP · нет соединения'), findsOneWidget);
    expect(calls, 2);
  });
}
