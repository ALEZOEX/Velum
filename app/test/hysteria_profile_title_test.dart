import 'package:flutter_test/flutter_test.dart';
import 'package:velum/imports.dart';
import 'package:velum/mobile_profile_info.dart';

void main() {
  for (final (scheme, marker) in [
    ('hy2', 'passMarker'),
    ('hysteria2', 'pass%40Marker'),
  ]) {
    test('$scheme masks a password repeated in the provider label', () {
      final uri = '$scheme://$marker@edge.invalid:443?peer=front.invalid';
      final profile = parseProfile('$uri#Edge%20$marker');
      final credential = Uri.decodeComponent(marker);

      expect(profile.name, 'Edge $credential');
      expect(mobileProfileTitle(profile), 'HYSTERIA2');
      final label = mobileSearchLabel(profile);
      expect(label, isNot(contains(credential.toLowerCase())));
      expect(label, contains('sni front.invalid'));
      expect(mobileProfileTitle(parseProfile('$uri#North')), 'North');
    });
  }
}
