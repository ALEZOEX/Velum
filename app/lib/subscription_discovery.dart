import 'dart:convert';

import 'imports.dart';
import 'models.dart';

// Apply the same header decoding and name limits as the client before
// allowing an optional second request, including on manual refresh.
bool _hasProfileTitle(Map<String, String> headers) {
  var title = headers['profile-title'] ?? '';
  if (title.startsWith('base64:')) {
    try {
      title = utf8.decode(base64.decode(base64.normalize(title.substring(7))));
    } on FormatException {
      return false;
    }
  }
  title = title.trim();
  if (title.contains('%')) {
    try {
      title = Uri.decodeComponent(title).trim();
    } on FormatException {
      // A literal percent sign is valid in a name.
    } on ArgumentError {
      // Keep the literal title, as for malformed percent escapes.
    }
  }
  return title.isNotEmpty &&
      title.length <= 200 &&
      !title.contains(RegExp(r'[\r\n\x00]'));
}

bool eligibleXraySource(Uri? source) =>
    source != null &&
    source.scheme == 'https' &&
    source.host.isNotEmpty &&
    source.path.isNotEmpty &&
    !source.hasQuery &&
    !source.hasFragment &&
    !source.authority.contains('@');

/// A second request is useful for providers that advertise a named
/// VLESS feed but also serve a richer JSON representation at the same path.
/// Never rewrite a signed query or try a custom client identity by default.
bool canDiscoverXray(
  Subscription sub,
  Uri source,
  SubscriptionImport original,
  Map<String, String> headers,
) =>
    !sub.fullXray &&
    !sub.originalOnly &&
    sub.userAgent == Subscription.defaultUserAgent &&
    sub.hiddenServers.isEmpty &&
    eligibleXraySource(source) &&
    _hasProfileTitle(headers) &&
    (original.format == SubscriptionFormat.encodedLinks ||
        original.format == SubscriptionFormat.links) &&
    original.profiles.isNotEmpty &&
    original.profiles.every((p) => p.uri.startsWith('vless://'));

/// Explain a skipped request without exposing the source or its headers.
/// Only offer a manual VLESS check for a link feed with VLESS servers.
String? skippedXrayMessage(
  Subscription sub,
  Uri source,
  SubscriptionImport original,
  Map<String, String> headers,
) {
  if (sub.fullXray ||
      sub.originalOnly ||
      (original.format != SubscriptionFormat.links &&
          original.format != SubscriptionFormat.encodedLinks) ||
      !original.profiles.any((p) => p.uri.startsWith('vless://'))) {
    return null;
  }
  const skipped = 'Полный список Xray не запрашивали.';
  if (sub.userAgent != Subscription.defaultUserAgent) return '$skipped Задан свой User-Agent.';
  if (sub.hiddenServers.isNotEmpty) return '$skipped Есть скрытые серверы.';
  if (!eligibleXraySource(source)) {
    return '$skipped Velum не меняет такую ссылку автоматически.';
  }
  if (!_hasProfileTitle(headers)) {
    return '$skipped Нет корректного названия подписки.';
  }
  return '$skipped Автопоиск доступен для списков из ссылок VLESS.';
}

/// Discovery requires complete alias groups. A missing or ambiguous label
/// cannot safely inherit a favourite, a local alias or the current selection.
/// Canonical keys are transient and must never be logged or persisted.
Map<String, Map<String, Profile>?> _aliases(Iterable<Profile> rows) {
  final groups = <String, Map<String, Profile>?>{};
  for (final p in rows) {
    final identity = vlessSubscriptionIdentity(
      p.providerUri,
      compareXrayDefaults: true,
    );
    if (identity == null) continue;
    final (key, label) = identity;
    final group = groups.putIfAbsent(key, () => {});
    if (group == null || group.containsKey(label)) {
      groups[key] = null;
    } else {
      group[label] = p;
    }
  }
  return groups;
}

// When refreshing an existing Xray feed the provider can add a *new*
// alias without changing any existing labels. Discovery and format
// changes must still preserve both complete sets.
bool _preservesLabels(
  Map<String, Profile> prior,
  Map<String, Profile> next, {
  required bool allowNewAliases,
}) =>
    (allowNewAliases || prior.length == next.length) &&
    prior.keys.every(next.containsKey);

// Older Xray imports interpreted literal %XX in names as URI escapes.
// Reserve exact rows first. A single legacy row must never be split across
// multiple new names. Validation and replacement must use the same mapping.
Map<String, String> legacyXrayAliases(
  Iterable<String> existing,
  List<Profile> incoming,
) {
  final saved = existing.toSet();
  final aliases = <String, String?>{};
  for (final p in incoming) {
    if (saved.contains(p.uri) || !p.name.contains('%')) continue;
    final old = Uri.parse(p.uri).replace(fragment: p.name).toString();
    if (saved.contains(old)) {
      aliases[old] = aliases.containsKey(old) ? null : p.uri;
    }
  }
  if (aliases.isEmpty) return const {};
  // A disappearing neighbour may make the whole group ambiguous even if
  // one name remains. Do not treat either side of a surviving labelled
  // transport as historical percent encoding, regardless of XHTTP defaults.
  (String, String)? labelled(String uri) =>
      vlessSubscriptionIdentity(uri, compareXrayDefaults: true);
  final before = saved.map(labelled).nonNulls.toSet();
  final after = incoming.map((p) => labelled(p.providerUri)).nonNulls.toSet();
  return {
    for (final entry in aliases.entries)
      if (entry.value case final next?)
        if (!after.contains(labelled(entry.key)) &&
            !before.contains(labelled(next)))
          entry.key: next,
  };
}

/// A changed group can hide the selected row even as the list grows.
/// Check just that source, never a similarly named row in another feed.
bool ambiguousXraySelection(
  Profile selected,
  Iterable<Profile> saved,
  List<Profile> incoming,
) {
  if (incoming.any((p) => p.providerUri == selected.providerUri)) return false;
  final key = vlessSubscriptionIdentity(
    selected.providerUri,
    compareXrayDefaults: true,
  )?.$1;
  if (key == null) return false;
  final targets = _aliases(incoming);
  if (!targets.containsKey(key)) return false;
  final legacy = legacyXrayAliases(saved.map((p) => p.providerUri), incoming);
  if (legacy.containsKey(selected.providerUri)) return false;
  final next = targets[key];
  final prior = _aliases(saved)[key];
  if (next == null || prior == null) return true;
  if (next.length == 1 && prior.length == 1) return false;
  return !_preservesLabels(prior, next, allowNewAliases: true);
}

/// Returns new URI -> old row for each wholly preserved labelled endpoint.
Map<String, Profile> matchingVlessRows(
  Iterable<Profile> before,
  Iterable<Profile> after, {
  bool allowNewAliases = false,
}) {
  final old = _aliases(before);
  final matches = <String, Profile>{};
  for (final entry in _aliases(after).entries) {
    final next = entry.value;
    final prior = old[entry.key];
    if (prior == null ||
        next == null ||
        !_preservesLabels(prior, next, allowNewAliases: allowNewAliases)) {
      continue;
    }
    for (final row in prior.entries) {
      matches[next[row.key]!.providerUri] = row.value;
    }
  }
  return matches;
}

bool isExpandedFeed(
  SubscriptionImport compact,
  SubscriptionImport full, {
  bool hasRoutingProposal = false,
}) {
  if (!full.format.isXray) return false;
  final before = compact.profiles.length;
  final after = full.profiles.length;
  // Auto and a validated set of shared rules can both add information
  // without adding new endpoints. A label alone is insufficient.
  final addsGroup = full.autoGroups == 1 && full.autoTransports.isNotEmpty;
  final addsRules = full.routing != null || hasRoutingProposal;
  if (after < before || (after == before && !addsGroup && !addsRules)) {
    return false;
  }
  return matchingVlessRows(compact.profiles, full.profiles).length == before;
}
