import 'route_profiles.dart';
import 'route_rules.dart';
import 'xray_rule_fields.dart';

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

String _tag(Object? raw) {
  if (raw is! String || raw.isEmpty || raw.trim() != raw) _unsupported();
  return raw;
}

Map<String, String> _protocols(Object? raw) {
  if (raw is! List || raw.isEmpty || raw.length > 503) _unsupported();
  final protocols = <String, String>{};
  for (final item in raw) {
    final outbound = xrayFields(item);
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
  final group = xrayFields(groups.single);
  const keys = {'tag', 'selector', 'fallbacktag', 'strategy'};
  if (!group.keys.every(keys.contains)) _unsupported();
  if (group.containsKey('strategy') && !xrayLeastPing(group['strategy'])) {
    _unsupported();
  }
  final name = _tag(group['tag']);
  final selectors = xrayStringList(group['selector'], limit: protocols.length);
  if (selectors == null) _unsupported();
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
  final row = xrayFields(raw);
  if (!row.containsKey('routing')) return [];
  final routing = xrayFields(row['routing']);
  const keys = {'domainstrategy', 'rules', 'balancers'};
  final strategy = routing['domainstrategy'];
  if (!routing.keys.every(keys.contains) ||
      routing.containsKey('domainstrategy') &&
          (strategy is! String || strategy.toLowerCase() != 'asis')) {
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
  final normalized = xrayRoutingRules(rules);
  for (final (index, rule) in normalized.indexed) {
    // Exactly one destination and one condition. Splitting a compound
    // field rule would turn an intersection into a union.
    if (rule.length != 3 || rule['type'] != 'field') _unsupported();
    final action = _action(rule, protocols, balancer);
    if (index == normalized.length - 1) {
      // Velum appends direct exclusions after profile rules. Preserve the
      // provider's explicit catch-all before they can take effect.
      if (rule['network'] != 'tcp,udp' || action != 'proxy') {
        _unsupported();
      }
      for (final transport in ['tcp', 'udp']) {
        result.add(_checked(action, 'protocol', transport));
      }
      break;
    }
    // Require one condition. Xray accepts both domain and domains, but
    // specifying both overwrites one list instead of combining them.
    final domains = rule.containsKey('domain') || rule.containsKey('domains');
    final condition = domains
        ? (rule['domain'] ?? rule['domains'])
        : rule['ip'];
    final values = xrayStringList(condition, limit: 498 - result.length);
    if (values == null) _unsupported();
    for (final value in values) {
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
