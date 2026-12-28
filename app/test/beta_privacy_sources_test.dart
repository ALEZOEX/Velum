import 'package:flutter_test/flutter_test.dart';
import 'package:velum/subscription_privacy.dart';

void main() {
  test('a numeric token prefix is not an HTTP diagnostic', () {
    for (final token in [
      '403-demo',
      '403.demo',
      '302/demo',
      '401@example.invalid',
    ]) {
      expect(
        safeSubscriptionReviewMessage('Подписка вернула HTTP $token'),
        isNull,
      );
    }
    expect(
      safeSubscriptionReviewMessage('Подписка вернула HTTP 403. token=demo'),
      'Подписка вернула HTTP 403.',
    );
  });
}
