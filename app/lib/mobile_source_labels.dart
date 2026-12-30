import 'client.dart';

export 'profile_numbers.dart' show duplicateProfileNumbers;
export 'subscription_labels.dart';

/// Reconstruct only the manual comparison action from saved profiles.
/// Discovery results are transient. A missing format is possible on upgrade.
bool offerMobileXrayReview(
  Subscription sub, {
  required bool hasVless,
  required String? notice,
}) =>
    !sub.fullXray &&
    !sub.originalOnly &&
    sub.error.isEmpty &&
    (notice != null ||
        hasVless &&
            (sub.importFormat == null ||
                sub.importFormat == SubscriptionFormat.links ||
                sub.importFormat == SubscriptionFormat.encodedLinks));
