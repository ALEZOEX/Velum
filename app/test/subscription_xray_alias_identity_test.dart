import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:velum/client.dart';

import 'fixtures/expanded_subscription_http.dart';
import 'fixtures/subscription_http.dart';

const _uuid = '00000000-0000-4000-8000-000000000001';
const _base = 'vless://$_uuid@edge.invalid:443';
const _ordered =
    '$_base?type=tcp&security=tls&encryption=none&sni=front.invalid';
const _reordered =
    '$_base?sni=front.invalid&security=tls&type=tcp&encryption=none';

void main() {
  group('manual Xray', () => _checkPreferences(discovery: false));
  group(
    'automatic discovery then manual Xray',
    () => _checkPreferences(discovery: true),
  );
}

void _checkPreferences({required bool discovery}) {
  for (final (label, original, withAlias, target, inherit) in [
    ('escaped sibling, reordered fields', _reordered, true, 'Third', false),
    ('escaped sibling, same field order', _ordered, true, 'Third', false),
    ('exact match with escaped sibling', _ordered, true, 'First', true),
    ('unique rename with reordered fields', _reordered, false, 'Third', true),
    (
      'a rename cannot also change escaping',
      _reordered.replaceFirst('front.invalid', 'front%2Einvalid'),
      false,
      'Third',
      false,
    ),
  ]) {
    test('Xray preferences with $label', () async {
      final links = [
        '$original#First',
        if (withAlias)
          '${original.replaceFirst('front.invalid', 'front%2Einvalid')}#Second',
      ];
      final full = jsonEncode([
        {
          'remarks': target,
          'protocol': 'vless',
          'settings': {'address': 'edge.invalid', 'port': 443, 'id': _uuid},
          'streamSettings': {
            'security': 'tls',
            'tlsSettings': {'serverName': 'front.invalid'},
          },
        },
      ]);
      final path = await Directory.systemTemp.createTemp('velum-alias-');
      addTearDown(() => path.delete(recursive: true));
      final client = VelumClient.android(
        directory: path,
        request: (_, _) => fail('Unexpected platform call'),
      )..state = 'disconnected';
      addTearDown(client.dispose);
      final calls = <String>[];
      await HttpOverrides.runZoned(
        () async {
          await client.importText(subscriptionTestUrl);
          // An ambiguous or smaller full response must not be committed by
          // automatic discovery. A deliberate review can still accept it.
          expect(calls, ['compact', if (discovery) 'full']);
          expect(client.subscriptions.single.fullXray, isFalse);
          expect(client.profiles, hasLength(links.length));
          final id = client.profiles.first.id;
          await client.toggleFavorite(0);
          await client.rename(0, 'Home');
          final review = await client.previewSubscription(
            client.subscriptions.single,
            fullXray: true,
          );
          await review.apply();
          expect(calls, ['compact', if (discovery) 'full', 'full']);
          final saved = client.profiles.single;
          expect(saved.uri, '$_ordered#$target');
          expect(saved.favorite, inherit);
          expect(saved.customName, inherit);
          expect(saved.name, inherit ? 'Home' : target);
          if (target == 'First') expect(saved.id, id);
        },
        createHttpClient: (_) => ExpandedSubscriptionHttp(
          links.join('\n'),
          full,
          calls,
          title: discovery,
        ),
      );
    });
  }
}
