import 'dart:io';

import 'route_profiles.dart';
import 'route_rules.dart';

/// Presets expand into ordinary, ordered rules. No hidden defaults or new
/// wire fields. A final transport pair takes precedence over legacy direct
/// exclusions, which remain intact when the user goes back to another profile.
enum RoutePreset {
  tunnel(
    'Весь трафик через VPN',
    'Весь TCP и UDP внутри Velum, включая прямые исключения.',
  ),
  except(
    'Выбранные напрямую',
    'Укажите домены, IP или CIDR. Остальное через VPN.',
  ),
  only(
    'Только выбранные через VPN',
    'Укажите IP или CIDR. Остальной TCP и UDP пойдёт напрямую. DNS остаётся через VPN.',
  );

  const RoutePreset(this.title, this.hint);
  final String title;
  final String hint;

  List<RouteRule> expand(String input) {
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
          validateRouteRule({
            'type': type,
            'value': value,
            'action': this == only ? 'proxy' : 'direct',
          }, android: true),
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

bool hasBroadDirect(Iterable<dynamic> rows) => rows.any((r) {
  if (r['action'] != 'direct') return false;
  final value = r['value'] as String;
  return switch (r['type']) {
    'protocol' => ['tcp', 'udp'].contains(value),
    'cidr' => RegExp(r'/0+$').hasMatch(value),
    'port' => RegExp(r'^0*1-65535$').hasMatch(value),
    _ => false,
  };
});

String routeImpact(RouteProfile p, String exclusions) {
  final rows = p.mode == 'rules' ? p.rules : <RouteRule>[];
  final direct = rows.where((r) => r['action'] == 'direct');
  return [
    'Правил в работе — ${rows.length}.',
    if (hasBroadDirect(rows)) 'Прямое правило охватывает целую сеть, транспорт или все порты. Соединения могут раскрыть ваш IP.',
    if (direct.isNotEmpty) 'Напрямую — ${direct.length}.',
    if (exclusions.trim().isNotEmpty)
      'После правил проверяются общие прямые исключения.',
  ].join(' ');
}
