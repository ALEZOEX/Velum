import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:velum/imports.dart';

void main() {
  test('escaped Base64 folds cannot bury a second URI in a label', () {
    const first = 'trojan://synthetic@192.0.2.1:443#On';
    const second = 'trojan://synthetic@192.0.2.2:443#Two';
    String encode(String text) => base64.encode(utf8.encode(text));

    // Both prefixes occupy 36 bytes, so their Base64 has no padding.
    for (final escape in ['%64', '%6\n4']) {
      String join(String prefix) =>
          '${encode(prefix).replaceFirst('d', escape)}\n${encode(second)}';

      expect(() => parseSubscription(join('${first}e')), throwsFormatException);
      final valid = parseSubscription(join('$first\n'));
      expect(valid.profiles.map((profile) => profile.uri), [first, second]);
    }
  });
}
