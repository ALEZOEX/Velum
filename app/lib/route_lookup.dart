import 'dart:io';

import 'route_profiles.dart';
import 'route_rules.dart';

/// Original row indices, including shadowed rows. This is a list filter.
/// Only pass criteria answered by the address to the existing matcher, so
/// an unrelated condition cannot suppress its onMatch callbacks.
Set<int> routeLookup(RoutingProfiles profiles, String address) {
  final ip = InternetAddress.tryParse(address.trim()) != null;
  final rules = profiles.active.rules;
  final indices = [
    for (final (i, rule) in rules.indexed)
      if (!profiles.invalidRows.contains(i) &&
          (ip
              ? rule['type'] == 'ip' || rule['type'] == 'cidr'
              : isDomainRule(rule['type'])))
        i,
  ];
  final matches = <int>{};
  previewRoute(
    [for (final i in indices) rules[i]],
    domain: ip ? '' : address,
    ip: ip ? address : '',
    onMatch: (i) => matches.add(indices[i]),
  );
  return matches;
}
