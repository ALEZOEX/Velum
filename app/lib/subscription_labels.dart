import 'models.dart';
import 'subscription_agent.dart';

// Old installations may contain URLs or credentials in the title.
String safeSubscriptionTitle(Subscription sub) =>
    sensitiveSubscriptionText(sub.title) ? 'Подписка' : sub.title;

/// Exact duration for saved subscription intervals, including custom values.
String subscriptionIntervalLabel(int minutes, {bool compact = false}) {
  if (minutes % 60 != 0) return '$minutes мин';
  return '${minutes ~/ 60}${compact ? 'ч' : ' ч'}';
}

/// Keep custom intervals intact when switching between presets and editing.
const subscriptionIntervalPresets = [60, 120, 360, 720, 1440];

/// Use the same positions as the Auto rows, even in a filtered list.
/// Never use the display label or an ordinal as the navigation key.
Map<String, String> subscriptionLabels(List<Subscription> sources) {
  final titles = sources.map(safeSubscriptionTitle).toList();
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

/// Identifiers stay independent of the displayed name and its ordinal.
Iterable<(Subscription, String)> labeledSubscriptions(
  List<Subscription> sources,
) sync* {
  final labels = subscriptionLabels(sources);
  for (final source in sources) {
    yield (source, labels[source.id]!);
  }
}
