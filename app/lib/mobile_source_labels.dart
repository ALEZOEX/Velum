import 'client.dart';
import 'subscription_agent.dart';

export 'profile_numbers.dart' show duplicateProfileNumbers;

// Old installations may contain URLs or credentials in the title.
String mobileSourceTitle(Subscription sub) =>
    sensitiveSubscriptionText(sub.title) ? 'Подписка' : sub.title;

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

/// Use the same positions as the Auto rows, even in a filtered list.
/// Never use the display label or an ordinal as the navigation key.
Map<String, String> mobileSourceLabels(List<Subscription> sources) {
  final titles = sources.map(mobileSourceTitle).toList();
  final seen = <String>{};
  final repeated = <String>{
    for (final title in titles)
      if (!seen.add(title.toLowerCase())) title.toLowerCase(),
  };
  return {
    for (final (index, sub) in sources.indexed)
      sub.id: repeated.contains(titles[index].toLowerCase())
          ? '№${index + 1} ${titles[index]}'
          : titles[index],
  };
}
