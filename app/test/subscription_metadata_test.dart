import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:velum/imports.dart';
import 'package:velum/subscription_metadata.dart';

String _encoded(String message) =>
    'base64:' + base64.encode(utf8.encode(message));

void main() {
  test(
    'only leading account fields are eligible for subscription discovery',
    () {
      const source =
          '#source: https://external.invalid/list\n'
          '#auto-update: 1\n'
          '#routing-enable: 1\n'
          '#routing: happ://routing/untrusted\n'
          '#user-agent: other\n'
          '#PROFILE-tiTLe: First\n'
          '#profile-title: First\n'
          '#subscription-userinfo: total=10\n'
          '#SUPPORT-URL: https://support.invalid:8443/path\n'
          '#profile-web-page-url: https://web.invalid/page\n'
          '#announce: Provider: notice\n'
          '\n'
          'trojan://synthetic@192.0.2.3:443#North\n'
          '#profile-title: Second\n'
          '#profile-update-interval: 1\n';
      final first = parseSubscription(source, detectXray: true);
      expect(first.preamble, {
        'profile-title': 'First',
        'subscription-userinfo': 'total=10',
        'support-url': 'https://support.invalid:8443/path',
        'profile-web-page-url': 'https://web.invalid/page',
        'announce': 'Provider: notice',
      });
      expect(first.profiles.single.name, 'North');
      expect(first.routing, isNull);
      expect(parseSubscription(source).preamble, isEmpty);
      expect(
        parseSubscription(
          base64.encode(utf8.encode(source)),
          detectXray: true,
        ).preamble,
        first.preamble,
      );
    },
  );

  test('ambiguous and excessive values cannot be revived by later lines', () {
    final tooLong = 'a' * 4097;
    for (final separator in [
      '\n',
      '\r',
      '\r\n',
      '\u2028',
      '\u2029',
      '\u0085',
    ]) {
      final result = subscriptionPreamble(
        [
          '#profile-title: $tooLong',
          '#profile-title: Later',
          '#support-url: https://a.invalid',
          '#Support-URL: https://b.invalid',
          '#support-url: https://a.invalid',
          '#announce: Not\u0000valid',
          '#profile-update-interval: 6',
          'socks://example.invalid:1080',
          '#profile-update-interval: 12',
        ].join(separator),
      );
      expect(result, {'profile-update-interval': '6'});
    }
  });

  test(
    'use the same decoded title for display and expanded list discovery',
    () {
      expect(providerTitle(_encoded('A%20B')), 'A B');
      expect(providerTitle('50%'), '50%');
      expect(providerTitle('Сообщение'), 'Сообщение');
      for (final value in [
        null,
        '',
        'a' * 201,
        'base64:////',
        'base64:!',
        'A%0AB',
        'one%E2%80%AEtwo',
        _encoded('one\x00two'),
      ]) {
        expect(providerTitle(value), isNull);
      }
    },
  );

  test('announcement is inert UTF-8 text with a bounded visible length', () {
    const text = 'Сообщение от поставщика';
    expect(providerAnnouncement(text), text);
    expect(providerAnnouncement(_encoded(text)), text);
    expect(providerAnnouncement(_encoded('Первая\r\nВторая')), 'Первая Вторая');
    expect(
      providerAnnouncement(_encoded('base64:VGVzdA==')),
      'base64:VGVzdA==',
    );
    for (final raw in [
      null,
      'base64:!!!!',
      'base64:/w==',
      _encoded('A\u202eB'),
      'bad\x00value',
      'n' * 4097,
    ]) {
      expect(providerAnnouncement(raw), isEmpty);
    }
    const glyph = 'и\u0306';
    expect(providerAnnouncement(glyph * 200), glyph * 200);
    expect(providerAnnouncement(glyph * 201), glyph * 199 + '…');
  });
}
