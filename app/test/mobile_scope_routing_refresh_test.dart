import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:velum/android_vpn.dart';
import 'package:velum/route_profiles.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('Android holds the old server and rules when app validation fails '
      'during a routing switch', () async {
    const vpn = MethodChannel('app.velum/vpn');
    const apps = MethodChannel('app.velum/apps');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    final directory = await Directory.systemTemp.createTemp('velum-scope-');
    addTearDown(() async {
      messenger.setMockMethodCallHandler(vpn, null);
      messenger.setMockMethodCallHandler(apps, null);
      await directory.delete(recursive: true);
    });

    final appCalls = <String>[];
    messenger.setMockMethodCallHandler(apps, (call) async {
      appCalls.add(call.method);
      return null;
    });
    const error =
        'Список приложений изменился. Отключите VPN и заново выберите приложения.';
    final requests = <Map<String, dynamic>>[];
    var status = <String, dynamic>{'state': 'disconnected'};
    messenger.setMockMethodCallHandler(vpn, (call) async {
      switch (call.method) {
        case 'directory':
          return directory.path;
        case 'status':
          return jsonEncode(status);
        case 'connect':
          requests.add(
            jsonDecode(call.arguments as String) as Map<String, dynamic>,
          );
          // Android retains the existing TUN but stops the engine when a
          // selected package no longer matches its saved identity.
          status = {
            'state': 'reconnecting',
            'serviceMode': 'android',
            'mode': 'tun',
            'activeProfile': '',
            'scopeInvalid': true,
            'error': error,
          };
          throw PlatformException(code: 'vpn_error', message: error);
        default:
          throw MissingPluginException();
      }
    });

    final client = await createAndroidClient();
    addTearDown(client.dispose);
    await client.importText(
      'trojan://fake@192.0.2.1:443#First\ntrojan://fake@192.0.2.2:443#Second',
    );
    const candidate = RouteProfile('Office', 'rules', [
      {'type': 'domain', 'value': 'office.invalid', 'action': 'direct'},
    ]);
    await client.saveSettings({
      'routeProfiles': [candidate.toJson()],
    });
    status = {
      'state': 'running',
      'mode': 'tun',
      'serviceMode': 'android',
      'activeProfile': client.profiles.first.fingerprint,
    };
    await client.refresh();
    final file = File('${directory.path}/profiles.json');
    final before = await file.readAsString();

    expect(await client.switchRoutingProfile(candidate.name), isFalse);
    await client.refresh();
    expect(client.status['scopeInvalid'], isTrue);
    expect(client.message, error);
    expect(client.profileSelectionLocked, isTrue);
    await client.activateProfile(1);

    expect(client.selected, 0);
    expect(client.settings['routeProfile'], defaultRouteProfile);
    expect(await file.readAsString(), before);
    expect(requests.single['uri'], client.profiles.first.uri);
    expect(requests.single['settings']['rules'], candidate.rules);
    expect(
      appCalls,
      isEmpty,
      reason: 'No automatic app policy reset or reread',
    );
  });
}
