import 'route_profiles.dart';
import 'route_rules.dart';
import 'xray_subscription.dart' show coversTcpAndUdp;

/// Extract a rules-only proposal from decoded, transport-validated Xray rows.
/// The caller still has to check Geo IDs against the local trusted catalog
/// and present the proposed routes for review. No provider settings are run.
RouteProfile? sharedXrayRouting(Object? decoded) {
  final rows = decoded is List ? decoded : [decoded];
  if (rows.length > 500) _unsupported();
  List<RouteRule>? shared;
  for (final row in rows) {
    final rules = _policy(row);
    if (shared != null && !_sameRules(shared, rules)) {
      throw const FormatException(
        'Профили Xray содержат разные правила маршрутизации.',
      );
    }
    shared ??= rules;
  }
  if (shared == null || shared.isEmpty) return null;
  return RouteProfile('Xray', 'rules', shared);
}

Never _unsupported() => throw const FormatException(
  'Правила маршрутизации Xray нельзя полностью перенести в Velum.',
);

bool _sameRules(List<RouteRule> first, List<RouteRule> next) {
  if (first.length != next.length) return false;
  for (final (i, rule) in first.indexed) {
    final other = next[i];
    if (rule['type'] != other['type'] ||
        rule['value'] != other['value'] ||
        rule['action'] != other['action']) {
      return false;
    }
  }
  return true;
}

// The server parser accepts case variants of Go struct fields. A variant
// must never hide an entire policy or shadow a second tag or protocol.
Map<String, Object?> _fields(Object? raw) {
  if (raw is! Map) _unsupported();
  final result = <String, Object?>{};
  for (final entry in raw.entries) {
    final name = entry.key;
    if (name is! String) _unsupported();
    final key = name.toLowerCase();
    if (result.containsKey(key)) _unsupported();
    result[key] = entry.value;
  }
  return result;
}

String _tag(Object? raw) {
  if (raw is! String || raw.isEmpty || raw.trim() != raw) _unsupported();
  return raw;
}

Map<String, String> _protocols(Object? raw) {
  if (raw is! List || raw.isEmpty || raw.length > 503) _unsupported();
  final protocols = <String, String>{};
  for (final item in raw) {
    final outbound = _fields(item);
    final tag = _tag(outbound['tag']);
    final protocol = outbound['protocol'];
    if (protocol is! String || protocols.containsKey(tag)) _unsupported();
    // A configured freedom redirect cannot be expressed as a direct rule.
    if (protocol != 'vless') {
      if (!const {'freedom', 'blackhole'}.contains(protocol) ||
          !outbound.keys.every(
            const {'tag', 'protocol', 'settings'}.contains,
          )) {
        _unsupported();
      }
      final settings = outbound['settings'];
      if (settings != null && (settings is! Map || settings.isNotEmpty)) {
        _unsupported();
      }
    }
    protocols[tag] = protocol;
  }
  return protocols;
}

// Never infer a proxy from a balancer's name. Every possible target,
// including the fallback and every raw prefix match, must use VLESS.
String? _balancer(List groups, Map<String, String> protocols) {
  if (groups.isEmpty) {
    if (protocols.values.where((p) => p == 'vless').length != 1) _unsupported();
    return null;
  }
  if (groups.length != 1) _unsupported();
  final group = _fields(groups.single);
  const keys = {'tag', 'selector', 'fallbacktag', 'strategy'};
  if (!group.keys.every(keys.contains)) _unsupported();
  if (group.containsKey('strategy')) {
    final strategy = _fields(group['strategy']);
    if (strategy.length != 1 || strategy['type'] != 'leastPing') _unsupported();
  }
  final name = _tag(group['tag']);
  final selectors = group['selector'];
  if (selectors is! List ||
      selectors.isEmpty ||
      selectors.length > protocols.length) {
    _unsupported();
  }
  // With separate own/partner prefixes require a single leastPing pool.
  // Every selector must contribute, and each VLESS tag must match exactly
  // once. Preserve the existing single-selector policy for older feeds.
  final multiple = selectors.length > 1;
  if (multiple) {
    if (!group.containsKey('strategy')) _unsupported();
    // Reject invalid Auto metadata even if a malformed tag matches it.
    for (final tag in [name, ...selectors]) {
      if (tag is! String ||
          tag.contains(RegExp(r'[\x00-\x1f\x7f]')) ||
          tag.runes.any((r) => r >= 0xd800 && r <= 0xdfff)) {
        _unsupported();
      }
    }
  }
  final matched = <String>{};
  for (final selector in selectors) {
    final prefix = _tag(selector);
    final before = matched.length;
    for (final entry in protocols.entries) {
      if (!entry.key.startsWith(prefix)) continue;
      if (entry.value != 'vless' || !matched.add(entry.key)) _unsupported();
    }
    if (matched.length == before) _unsupported();
  }
  if (multiple &&
      matched.length != protocols.values.where((p) => p == 'vless').length) {
    _unsupported();
  }
  if (group.containsKey('fallbacktag') &&
      protocols[group['fallbacktag']] != 'vless') {
    _unsupported();
  }
  return name;
}

String _action(
  Map<String, Object?> rule,
  Map<String, String> protocols,
  String? balancer,
) {
  if (rule.containsKey('balancertag')) {
    if (balancer == null || rule['balancertag'] != balancer) _unsupported();
    return 'proxy';
  }
  final target = _tag(rule['outboundtag']);
  return switch ((target, protocols[target])) {
    ('block', 'blackhole') => 'block',
    ('direct', 'freedom') => 'direct',
    ('proxy', 'vless') when balancer == null => 'proxy',
    _ => _unsupported(),
  };
}

List<RouteRule> _policy(Object? raw) {
  final row = _fields(raw);
  if (!row.containsKey('routing')) return [];
  final routing = _fields(row['routing']);
  const keys = {'domainstrategy', 'rules', 'balancers'};
  if (!routing.keys.every(keys.contains) ||
      routing.containsKey('domainstrategy') &&
          routing['domainstrategy'] != 'AsIs') {
    _unsupported();
  }
  final groups = routing.containsKey('balancers')
      ? routing['balancers']
      : const [];
  final rules = routing.containsKey('rules') ? routing['rules'] : const [];
  if (groups is! List || rules is! List || rules.length > 500) _unsupported();
  if (rules.isEmpty && groups.isEmpty) return [];
  if (rules.isEmpty) _unsupported();

  final protocols = _protocols(row['outbounds']);
  final balancer = _balancer(groups, protocols);
  final result = <RouteRule>[];
  for (final (index, item) in rules.indexed) {
    final rule = _fields(item);
    // Exactly one destination and one condition. Splitting a compound
    // field rule would turn an intersection into a union.
    if (rule.length != 3 || rule['type'] != 'field') _unsupported();
    final action = _action(rule, protocols, balancer);
    if (index == rules.length - 1) {
      // Velum appends direct exclusions after profile rules. Preserve the
      // provider's explicit catch-all before they can take effect.
      if (!coversTcpAndUdp(rule['network']) || action != 'proxy') {
        _unsupported();
      }
      for (final transport in ['tcp', 'udp']) {
        result.add(_checked(action, 'protocol', transport));
      }
      break;
    }
    final domains = rule.containsKey('domain');
    final values = rule[domains ? 'domain' : 'ip'];
    if (values is! List ||
        values.isEmpty ||
        values.length + result.length > 498) {
      _unsupported();
    }
    for (final value in values) {
      if (value is! String) _unsupported();
      final (type, text) = switch (value) {
        _ when domains && value.startsWith('domain:') => (
          'domain',
          value.substring(7),
        ),
        _ when domains && value.startsWith('full:') => (
          'domainExact',
          value.substring(5),
        ),
        _ when domains && value.startsWith('geosite:') => (
          'geosite',
          value.substring(8),
        ),
        _ when domains => _unsupported(),
        _ when value.startsWith('geoip:') => ('geoip', value.substring(6)),
        _ => (value.contains('/') ? 'cidr' : 'ip', value),
      };
      result.add(_checked(action, type, text));
    }
  }
  return result;
}

RouteRule _checked(String action, String type, String value) {
  if (value.trim() != value || value.startsWith('.')) _unsupported();
  try {
    return validateRouteRule(
      {'type': type, 'action': action, 'value': value},
      android: true,
      stored: true,
    );
  } on FormatException {
    _unsupported();
  }
}
