import 'package:flutter_test/flutter_test.dart';
import 'package:velum/subscription_labels.dart';

void main() {
  test('interval labels never round a partial hour down', () {
    for (final minutes in [15, 59, 61, 90, 119, 1441, 10079]) {
      expect(subscriptionIntervalLabel(minutes), '$minutes мин');
      expect(subscriptionIntervalLabel(minutes, compact: true), '$minutes мин');
    }
    for (final minutes in [...subscriptionIntervalPresets, 10080]) {
      final hours = minutes ~/ 60;
      expect(subscriptionIntervalLabel(minutes), '$hours ч');
      expect(subscriptionIntervalLabel(minutes, compact: true), '${hours}ч');
    }
  });
}
