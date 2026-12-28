import 'package:flutter_test/flutter_test.dart';
import 'package:velum/subscription_source.dart';

void main() {
  test('rejects a second query marker hiding a format selector', () {
    final source = Uri.parse('https://example.test/??format=links&format=xray');
    expect(() => xraySubscriptionSource(source), throwsFormatException);
  });
}
