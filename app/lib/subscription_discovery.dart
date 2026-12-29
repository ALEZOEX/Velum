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
    sub.userAgent == 'Velum/0.2' &&
    sub.hiddenServers.isEmpty &&
    source.scheme == 'https' &&
    source.path.isNotEmpty &&
    !source.hasQuery &&
    !source.hasFragment &&
    !source.authority.contains('@') &&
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
  if (sub.userAgent != 'Velum/0.2') return '$skipped Задан свой User-Agent.';
  if (sub.hiddenServers.isNotEmpty) return '$skipped Есть скрытые серверы.';
  if (source.path.isEmpty || source.hasQuery || source.hasFragment) {
    return '$skipped Velum не меняет такую ссылку автоматически.';
  }
  if (!_hasProfileTitle(headers)) {
    return '$skipped Нет корректного названия подписки.';
  }
  return '$skipped Автопоиск доступен для списков из ссылок VLESS.';
}

/// Alias groups are indivisible. A label that disappeared or became ambiguous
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

/// Returns new URI -> old row for each wholly preserved labelled endpoint.
Map<String, Profile> matchingVlessRows(
  Iterable<Profile> before,
  Iterable<Profile> after,
) {
  final old = _aliases(before);
  final matches = <String, Profile>{};
  for (final entry in _aliases(after).entries) {
    final next = entry.value;
    final prior = old[entry.key];
    if (prior == null ||
        next == null ||
        prior.length != next.length ||
        !prior.keys.every(next.containsKey)) {
      continue;
    }
    for (final row in next.entries) {
      matches[row.value.providerUri] = prior[row.key]!;
    }
  }
  return matches;
}

bool isExpandedFeed(
  SubscriptionImport compact,
  SubscriptionImport full, {
  bool hasRoutingProposal = false,
}) {
  if (full.format != SubscriptionFormat.xray) return false;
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
