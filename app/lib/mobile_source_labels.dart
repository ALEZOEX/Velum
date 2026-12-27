import 'client.dart';
import 'subscription_agent.dart';

// Old installations may contain URLs or credentials in the title.
String mobileSourceTitle(Subscription sub) =>
    sensitiveSubscriptionText(sub.title) ? 'Подписка' : sub.title;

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

Map<Profile, int> duplicateProfileNumbers(List<Profile> profiles) {
  final seen = <String>{};
  final repeated = <String>{
    for (final p in profiles)
      if (!seen.add(p.name)) p.name,
  };
  return {
    for (final (index, p) in profiles.indexed)
      if (repeated.contains(p.name)) p: index + 1,
  };
}
