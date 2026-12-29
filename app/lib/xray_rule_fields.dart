// Xray decodes JSON into case-insensitive Go struct fields. A duplicate
// spelling must not hide a second target, label, or restriction.
Map<String, Object?> xrayFields(Object? raw) {
  if (raw is! Map) throw const FormatException();
  final result = <String, Object?>{};
  for (final entry in raw.entries) {
    final name = entry.key;
    if (name is! String) throw const FormatException();
    final key = name.toLowerCase();
    if (result.containsKey(key)) throw const FormatException();
    result[key] = entry.value;
  }
  return result;
}

/// Xray StringList splits comma-separated strings without trimming. An
/// array already contains the final values, even if a value has a comma.
/// Stop at the consumer's bound before allocating a large split result.
List<String>? xrayStringList(Object? input, {required int limit}) {
  if (limit < 1) return null;
  final result = <String>[];
  if (input is String) {
    var start = 0;
    while (result.length < limit) {
      final comma = input.indexOf(',', start);
      final end = comma < 0 ? input.length : comma;
      if (start == end) return null;
      result.add(input.substring(start, end));
      if (comma < 0) return result;
      start = end + 1;
    }
    return null;
  }
  if (input is! List || input.isEmpty || input.length > limit) return null;
  for (final entry in input) {
    if (entry is! String || entry.isEmpty) return null;
    result.add(entry);
  }
  return result;
}

/// Xray lowercases this enum, never the outbound tags. The pinned
/// leastPing strategy has no settings that Velum could safely translate.
bool xrayLeastPing(Object? raw) {
  try {
    final strategy = xrayFields(raw);
    final kind = strategy['type'];
    final settings = strategy['settings'];
    return kind is String &&
        kind.toLowerCase() == 'leastping' &&
        strategy.keys.every(const {'type', 'settings'}.contains) &&
        (settings == null || settings is Map && settings.isEmpty);
  } on FormatException {
    return false;
  }
}

// NetworkList in Xray splits a string on commas, but never splits an
// array element. It accepts TCP and UDP case-insensitively without trimming.
String? _network(Object? value) {
  if (value is String && value.length > 'tcp,udp'.length) return null;
  final list = xrayStringList(value, limit: 2);
  if (list == null) return null;
  final parts = <String>[];
  for (final part in list) {
    if (part.length != 3) return null;
    final token = part.toLowerCase();
    if (token != 'tcp' && token != 'udp') return null;
    parts.add(token);
  }
  if (parts.length == 1) return parts.single;
  return parts.first == parts.last ? null : 'tcp,udp';
}

typedef _Rule = Map<String, Object?>;

// Only merge the last two pure network predicates with identical targets.
// Never collapse an intervening rule, a restriction or a direct/proxy split.
bool _paired(_Rule a, _Rule b) {
  if (a['type'] != b['type'] ||
      a.containsKey('type') != b.containsKey('type')) {
    return false;
  }
  final target = a.containsKey('balancertag') ? 'balancertag' : 'outboundtag';
  final keys = {'type', 'network', target};
  return a[target] is String &&
      a[target] == b[target] &&
      a.keys.every(keys.contains) &&
      b.keys.every(keys.contains) &&
      ((a['network'] == 'tcp' && b['network'] == 'udp') ||
          (a['network'] == 'udp' && b['network'] == 'tcp'));
}

/// Both the provider group and the proposed routes must agree on what
/// constitutes a terminal TCP + UDP rule. Operate on copies, never the feed.
List<Map<String, Object?>> xrayRoutingRules(List raw) {
  if (raw.length > 500) throw const FormatException();
  final labels = <String>{};
  final rules = <_Rule>[];
  for (final item in raw) {
    final rule = xrayFields(item);
    if (rule.containsKey('ruletag')) {
      // ruleTag identifies a rule in Xray. It is not a match or destination.
      final name = rule.remove('ruletag');
      if (name is! String || name.isNotEmpty && !labels.add(name)) {
        throw const FormatException();
      }
    }
    if (rule.containsKey('network')) {
      rule['network'] = _network(rule['network']);
    }
    rules.add(rule);
  }
  if (rules.length >= 2 && _paired(rules[rules.length - 2], rules.last)) {
    rules.removeLast();
    rules.last['network'] = 'tcp,udp';
  }
  return rules;
}
