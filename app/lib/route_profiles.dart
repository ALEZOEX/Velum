import 'dart:convert';

import 'route_rules.dart';

const defaultRouteProfile = 'Основной';

String routeProfileName(Object? text) {
  if (text is! String ||
      !RegExp(
        r'^[\p{L}\p{M}\p{N} _().-]{1,64}$',
        unicode: true,
      ).hasMatch(text) ||
      text.trim().isEmpty) {
    throw const FormatException(
      'Введите имя профиля до 64 символов без ссылок и спецсимволов.',
    );
  }
  return text.trim();
}

List<RouteRule> routeRules(
  Object? rows, {
  required bool android,
  RouteCatalog catalog = const {},
  bool stored = false,
}) {
  if (rows is! List || rows.length > 500) {
    throw const FormatException('В профиле допускается до 500 правил.');
  }
  return [
    for (final row in rows)
      validateRouteRule(
        row,
        android: android,
        catalog: catalog,
        stored: stored,
      ),
  ];
}

class RouteProfile {
  const RouteProfile(this.name, this.mode, this.rules);
  final String name, mode;
  final List<RouteRule> rules;

  factory RouteProfile.parse(
    Object? raw, {
    required bool android,
    RouteCatalog catalog = const {},
    bool stored = false,
  }) {
    if (raw is! Map ||
        raw.length != 3 ||
        !['global', 'rules'].contains(raw['routeMode'])) {
      throw const FormatException('Проверьте имя, режим и правила профиля.');
    }
    return RouteProfile(
      routeProfileName(raw['name']),
      raw['routeMode'] as String,
      routeRules(
        raw['rules'],
        android: android,
        catalog: catalog,
        stored: stored,
      ),
    );
  }

  factory RouteProfile.import(
    String text, {
    required bool android,
    RouteCatalog catalog = const {},
  }) {
    if (utf8.encode(text).length > 1024 * 1024) {
      throw const FormatException('Профиль больше 1 МБ.');
    }
    final dynamic json;
    try {
      json = jsonDecode(text);
    } on FormatException {
      throw const FormatException('Проверьте синтаксис JSON.');
    }
    if (json is! Map<String, dynamic> ||
        json.remove('format') != 'velum-routing') {
      throw const FormatException('Нужен JSON маршрутизации Velum.');
    }
    // Older exports do not include a profile name.
    if (!json.containsKey('name')) json['name'] = 'Импортированный';
    return RouteProfile.parse(json, android: android, catalog: catalog);
  }

  RouteProfile copyWith({String? name, String? mode, List<RouteRule>? rules}) =>
      RouteProfile(name ?? this.name, mode ?? this.mode, rules ?? this.rules);

  Map<String, dynamic> toJson() => {
    'name': name,
    'routeMode': mode,
    'rules': rules,
  };
  String export() =>
      const JsonEncoder.withIndent('  ')
          .convert({'format': 'velum-routing', ...toJson()});
}

// The selected profile stays in the original flat fields. Keep only the
// other profiles in routeProfiles so there are no two copies to reconcile.
class RoutingProfiles {
  const RoutingProfiles(
    this.active,
    this.others, {
    this.invalidRows = const {},
  });
  final Set<int> invalidRows;
  final RouteProfile active;
  final List<RouteProfile> others;

  factory RoutingProfiles.read(
    Map<String, dynamic> settings, {
    required bool android,
    bool retainLegacy = false,
  }) {
    final rows = settings.containsKey('routeProfiles')
        ? settings['routeProfiles']
        : const [];
    final name = routeProfileName(
      settings.containsKey('routeProfile')
          ? settings['routeProfile']
          : defaultRouteProfile,
    );
    final mode = settings['routeMode'];
    final raw = settings['rules'];
    if (mode != 'global' && mode != 'rules' ||
        raw is! List ||
        raw.length > 500) {
      throw const FormatException(
        'Проверьте режим и количество правил (до 500).',
      );
    }
    final rules = <RouteRule>[];
    final invalid = <int>{};
    for (final row in raw) {
      try {
        rules.add(validateRouteRule(row, android: android, stored: true));
      } on FormatException {
        // The original flat editor allowed arbitrary nonempty values, even
        // malformed networks. Keep those rows locally so they can be repaired.
        if (!retainLegacy ||
            row is! Map ||
            row.length != 3 ||
            !['domain', 'cidr', 'process'].contains(row['type']) ||
            !routeActions.containsKey(row['action']) ||
            row['value'] is! String ||
            (row['value'] as String).trim().isEmpty ||
            (row['value'] as String).length > 1024) {
          rethrow;
        }
        invalid.add(rules.length);
        rules.add(Map<String, String>.from(row));
      }
    }
    final active = RouteProfile(name, mode as String, rules);
    if (rows is! List || rows.length >= 50) {
      throw const FormatException('Допускается до 50 профилей маршрутизации.');
    }
    final names = {active.name.toLowerCase()};
    final others = <RouteProfile>[];
    for (final row in rows) {
      final profile = RouteProfile.parse(row, android: android, stored: true);
      if (!names.add(profile.name.toLowerCase())) {
        throw const FormatException('Такое имя профиля уже есть.');
      }
      others.add(profile);
    }
    return RoutingProfiles(active, others, invalidRows: invalid);
  }

  RoutingProfiles update(RouteProfile profile) =>
      RoutingProfiles(profile, others);
  RoutingProfiles add(RouteProfile profile) =>
      RoutingProfiles(active, [...others, profile]);
  RoutingProfiles select(RouteProfile profile) =>
      RoutingProfiles(profile, [active, ...others.where((p) => p != profile)]);
  RoutingProfiles remove(RouteProfile profile) =>
      RoutingProfiles(active, [...others]..remove(profile));

  Map<String, dynamic> patch() => {
    'routeProfile': active.name,
    'routeMode': active.mode,
    'rules': active.rules,
    'routeProfiles': others.map((p) => p.toJson()).toList(),
  };
}
