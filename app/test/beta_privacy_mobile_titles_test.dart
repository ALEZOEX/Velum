import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:velum/imports.dart';
import 'package:velum/mobile_profile_info.dart';

void main() {
  test('profile labels cannot republish credentials in mobile search', () {
    final login = base64Url.encode(utf8.encode('aes-128-gcm:demo42'));
    final vmess = base64.encode(
      utf8.encode(
        jsonEncode({
          'add': 'edge.invalid',
          'port': 443,
          'id': 'demo42',
          'ps': 'North demo42',
        }),
      ),
    );
    for (final raw in [
      'trojan://demo42@edge.invalid:443#demo42',
      'trojan://demo%4042@edge.invalid:443#North%20demo%4042',
      'socks5://user:demo42@edge.invalid:443#demo42',
      'ss://$login@edge.invalid:443#demo42',
      'vmess://$vmess',
    ]) {
      final profile = parseProfile(raw);
      final label = mobileSearchLabel(profile);
      expect(label, isNot(contains('demo')));
      expect(label, contains('edge.invalid:443'));
      expect(mobileProfileTitle(profile), profile.protocol);
      expect(profile.name, contains('demo'));
      expect(profile.uri, raw);
    }
    final ordinary = parseProfile('trojan://p@edge.invalid:443#Europe');
    expect(mobileProfileTitle(ordinary), 'Europe');
    expect(mobileSearchLabel(ordinary), startsWith('europe '));
  });
}
