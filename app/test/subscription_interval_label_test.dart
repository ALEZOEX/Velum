import 'package:flutter_test/flutter_test.dart';
import 'package:velum/subscription_labels.dart';

void main() {
  test('interval labels never round a partial hour down', () {
    for (final minutes in [15, 59, 61, 90, 119, 1441, 10079]) {
      expect(subscriptionIntervalLabel(minutes), '$minutes мин');
      expect(subscriptionIntervalLabel(minutes, compact: true), '$minutes мин');
    }
    const expected = {60: 1, 120: 2, 360: 6, 720: 12, 1440: 24};
    expect(subscriptionIntervalPresets, orderedEquals(expected.keys));
    for (final entry in {...expected, 10080: 168}.entries) {
      final minutes = entry.key;
      final hours = entry.value;
      expect(subscriptionIntervalLabel(minutes), '$hours ч');
      expect(subscriptionIntervalLabel(minutes, compact: true), '$hoursч');
    }
  });
}
