import 'package:flutter_test/flutter_test.dart';
import 'package:velum/mobile_profile_info.dart';
import 'package:velum/models.dart';

void main() {
  const raw = 'vless://user%40marker@edge.invalid:443?pbk=publicMarker'
      '&path=%2FpathMarker&privateKey=privateMarker';

  test('masked titles contribute only the protocol to search', () {
    for (final title in [
      'Edge vless://marker@edge.invalid',
      'Edge 00000000-0000-4000-8000-000000000001',
      'Edge Bearer marker',
      'api_key=marker',
      'password:marker',
      'Private Key = marker',
      'Edge publicMarker',
      'Edge /pathMarker',
      'Edge privateMarker',
      'Edge user%40marker',
      'Edge user@marker',
    ]) {
      final profile = Profile(raw, title);
      expect(mobileProfileTitle(profile), 'VLESS');
      expect(mobileSearchLabel(profile), 'vless edge.invalid:443 vless · tcp');
      expect(profile.name, title);
    }
  });

  test('ordinary names retain their spelling and remain searchable', () {
    for (final title in ['Север / 01', 'Frankfurt · TLS', 'Token Ring']) {
      final profile = Profile(raw, title);
      expect(mobileProfileTitle(profile), title);
      expect(mobileSearchLabel(profile), startsWith(title.toLowerCase()));
    }
  });

  test('other protocols use their own display label', () {
    const profile = Profile('hy2://user@edge.invalid:443', 'Basic marker');
    expect(mobileProfileTitle(profile), 'HYSTERIA2');
  });
}
