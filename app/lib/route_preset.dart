import 'dart:convert';
import 'dart:io';

import 'route_profiles.dart';
import 'route_rules.dart';

/// Simple modes and Geo profiles share a picker, but Geo profiles must be
/// checked against the installed catalog and saved inactive like file imports.
sealed class RoutingChoice {}

enum GeoRoutePreset implements RoutingChoice {
  ru('GeoIP RU напрямую', 'GeoIP RU напрямую', []),
  games(
    'Steam и Epic через VPN',
    'Домены Steam и Epic через VPN. GeoIP RU напрямую',
    ['steam', 'epicgames'],
  ),
  fiveGames(
    'Пять игровых сервисов через VPN',
    'Домены пяти игровых сервисов через VPN. GeoIP RU напрямую',
    ['epicgames', 'steam', 'riot', 'xbox', 'playstation'],
  );

  const GeoRoutePreset(this.title, this._name, this._sites);
  final String title;
  final String _name;
  final List<String> _sites;

  String get summary => switch (this) {
    ru => 'По IP-адресу, независимо от доменной зоны.',
    games => 'Сначала домены Steam и Epic, затем прямой выход по GeoIP RU.',
    fiveGames =>
      'Сначала домены Epic, Steam, Riot, Xbox и PlayStation, затем прямой выход по GeoIP RU.',
  };

  String get confirmation => [
    summary,
    'Прямой выход по GeoIP RU раскрывает ваш обычный IP.',
    if (_sites.isNotEmpty)
      'Если домен игры скрыт, сработает правило по IP.',
    'Не подходит для WireGuard. Профиль сохранится без включения.',
  ].join(' ');

  // Keep the domain rules above the broader direct rule. The exported
  // examples are checked against these exact ordered profiles in tests.
  RouteProfile get profile => RouteProfile(_name, 'rules', [
    for (final site in _sites)
      {'type': 'geosite', 'value': site, 'action': 'proxy'},
    {'type': 'geoip', 'value': 'ru', 'action': 'direct'},
  ]);
}

/// The list preset leaves unmatched traffic to the user's exclusions and
/// default route. The other presets end in two explicit transport rules
/// that take precedence over exclusions without changing them.
enum RoutePreset implements RoutingChoice {
  tunnel(
    'Весь трафик через VPN',
    'Весь TCP и UDP внутри Velum, включая прямые исключения.',
  ),
  except(
    'Выбранные напрямую',
    'Укажите домены, IP или CIDR. Для них соединения пойдут напрямую и могут раскрыть ваш IP. '
    'Это касается и DNS для выбранных доменов и поддоменов. Остальной трафик TCP и UDP пойдёт через VPN.',
  ),
  only(
    'Только выбранные через VPN',
    'Укажите IP или CIDR для VPN. Остальной трафик TCP и UDP пойдёт напрямую и может раскрыть ваш IP. '
    'Перехваченные DNS-запросы пойдут через VPN.',
  ),
  list(
    'Правила из списка',
    'Домены и сети CIDR. Выберите прокси, прямой выход или блокировку.',
  );

  const RoutePreset(this.title, this.hint);
  final String title;
  final String hint;

  // Keep the four choices scannable. Entry and confirmation show the full
  // DNS and address scope from hint before a route can be saved.
  String get summary => switch (this) {
    except => 'Прямой доступ к доменам и IP. Остальное через VPN.',
    only => 'Для указанных IP и сетей. Остальной TCP и UDP напрямую.',
    _ => hint,
  };

  List<RouteRule> expand(String input, {String listAction = 'proxy'}) {
    if (this == list) return parseRouteList(input, listAction).rules;
    final values = input
        .split(RegExp(r'[,\s]+'))
        .where((s) => s.isNotEmpty)
        .toSet();
    if (this != tunnel && (values.isEmpty || values.length > 498)) {
      throw const FormatException('Укажите от 1 до 498 адресов.');
    }
    final rules = <RouteRule>[];
    if (this != tunnel) {
      for (final value in values) {
        final type = value.contains('/')
            ? 'cidr'
            : InternetAddress.tryParse(value) != null
            ? 'ip'
            : 'domain';
        if (type == 'domain' && this == only) {
          throw const FormatException(
            'Для этого режима укажите IP или CIDR. Если приложение скроет имя, доменное правило может не сработать.',
          );
        }
        rules.add(
          validateRouteRule(
            {
              'type': type,
              'value': value,
              'action': this == only ? 'proxy' : 'direct',
            },
            android: true,
            allowSingleLabel: false,
          ),
        );
      }
    }
    return [
      ...rules,
      for (final transport in ['tcp', 'udp'])
        {
          'type': 'protocol',
          'value': transport,
          'action': this == only ? 'direct' : 'proxy',
        },
    ];
  }
}

/// Parse the entire paste before exposing any rules to the editor. Domain
/// normalization and the accepted address families follow the rule editor.
({List<RouteRule> rules, int duplicates}) parseRouteList(
  String input,
  String action,
) {
  const maxBytes = 1024 * 1024;
  if (input.length > maxBytes || utf8.encode(input).length > maxBytes) {
    throw const FormatException('Список больше 1 МБ.');
  }
  final rules = <RouteRule>[];
  final seen = <String>{};
  var duplicates = 0;
  for (final (index, line) in LineSplitter.split(input).indexed) {
    final value = line.trim();
    if (value.isEmpty) continue;
    try {
      final network = value.contains('/');
      final rule = validateRouteRule(
        {'type': network ? 'cidr' : 'domain', 'value': value, 'action': action},
        android: true,
        allowSingleLabel: false,
      );
      if (network) {
        final parts = value.split('/');
        final bytes = InternetAddress(parts.first).rawAddress;
        final prefix = int.parse(parts.last);
        // Never silently widen a pasted host address into a whole network.
        for (var i = prefix ~/ 8; i < bytes.length; i++) {
          final hostBits = (8 * (i + 1) - prefix).clamp(0, 8);
          if (bytes[i] & ((1 << hostBits) - 1) != 0) {
            throw const FormatException(
              'Укажите начало сети CIDR, например 192.0.2.0/24.',
            );
          }
        }
        final address = InternetAddress.fromRawAddress(bytes).address;
        rule['value'] = '$address/$prefix';
      }
      if (!seen.add(rule['value']!)) {
        duplicates++;
        continue;
      }
      if (rules.length == 500) {
        throw const FormatException('В профиле допускается до 500 правил.');
      }
      rules.add(rule);
    } on FormatException catch (e) {
      throw FormatException('Строка ${index + 1}. ${e.message}');
    }
  }
  if (rules.isEmpty) {
    throw const FormatException('Введите домен или сеть CIDR.');
  }
  return (rules: rules, duplicates: duplicates);
}

bool hasBroadDirect(Iterable<dynamic> rows) => rows.any((r) {
  if (r['action'] != 'direct') return false;
  final value = r['value'] as String;
  return switch (r['type']) {
    'domain' => !value.contains('.'),
    'protocol' => ['tcp', 'udp'].contains(value),
    'cidr' => RegExp(r'/0+$').hasMatch(value),
    'port' => RegExp(r'^0*1-65535$').hasMatch(value),
    _ => false,
  };
});

bool hasDirectFallback(List<RouteRule> rows) {
  // The first explicit rule for each transport wins, even after reordering.
  bool direct(String transport) {
    for (final row in rows) {
      if (row['type'] == 'protocol' && row['value'] == transport) {
        return row['action'] == 'direct';
      }
    }
    return false;
  }

  return direct('tcp') && direct('udp');
}

String routeImpact(RouteProfile p, String exclusions) {
  final rows = p.mode == 'rules' ? p.rules : <RouteRule>[];
  final direct = rows.where((r) => r['action'] == 'direct');
  final directFallback = hasDirectFallback(rows);
  return [
    'Правил в работе — ${rows.length}.',
    if (directFallback)
      'Если предыдущие правила не сработают, трафик TCP и UDP пойдёт напрямую. Это может раскрыть ваш IP.'
    else if (hasBroadDirect(rows))
      'Прямое правило охватывает целую доменную зону, сеть, транспорт или все порты. Соединения могут раскрыть ваш IP.',
    if (direct.isNotEmpty) 'Напрямую — ${direct.length}.',
    if (!directFallback && exclusions.trim().isNotEmpty)
      'После правил проверяются общие прямые исключения.',
  ].join(' ');
}
