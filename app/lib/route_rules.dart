import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

typedef RouteRule = Map<String, String>;
typedef RouteCatalog = Map<String, Set<String>>;

const routeTypes = {
  'domain': 'Домен и поддомены',
  'cidr': 'Сеть CIDR',
  'ip': 'IP-адрес',
  'port': 'Порт или диапазон',
  'protocol': 'Протокол',
  'process': 'Процесс',
  'geoip': 'GeoIP',
  'geosite': 'GeoSite',
};
const routeActions = {
  'direct': 'Напрямую',
  'proxy': 'Через прокси',
  'block': 'Блокировать',
};
const routeProtocols = [
  'tcp',
  'udp',
  'http',
  'tls',
  'quic',
  'bittorrent',
  'stun',
];

final _domainLabel = RegExp(r'^[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?$');
final _catalogId = RegExp(r'^[a-z][a-z0-9_-]{0,31}$');
final _unsafeText = RegExp(r'[\x00-\x1f\x7f\u202a-\u202e\u2066-\u2069]');

// Import accepts literal process names and absolute Unix paths, not a command,
// a share URL or a connection string. Never try to expand a path or run it.
bool _validProcess(String value) {
  if (value.startsWith('/') &&
      (value.startsWith('//') || value.endsWith('/'))) {
    return false;
  }
  if (!value.startsWith('/') && value.contains('/')) return false;
  if (value.split('/').any((part) => part == '..' || part == '.')) return false;
  return !RegExp(r'''[:@?#=;&|<>"`$%\\]''').hasMatch(value) &&
      !RegExp(
        r'^(?:bearer|basic|token|password)\s',
        caseSensitive: false,
      ).hasMatch(value);
}

String _domain(String value) {
  final name = value.toLowerCase().replaceFirst(RegExp(r'^\.'), '');
  if (name.length > 253 ||
      !name.contains('.') ||
      !name.split('.').every(_domainLabel.hasMatch) ||
      RegExp(r'^[0-9.]+$').hasMatch(name)) {
    throw const FormatException(
      'Введите домен с точкой без URL и маски. Для кириллицы используйте Punycode.',
    );
  }
  return name;
}

Uint8List _address(String value, {bool unmap = true}) {
  final result = InternetAddress.tryParse(value);
  if (result == null || value.contains('%') || value.startsWith('[')) {
    throw const FormatException(
      'Введите IP-адрес IPv4 или IPv6 без зоны и порта.',
    );
  }
  final bytes = result.rawAddress;
  if (unmap &&
      bytes.length == 16 &&
      bytes.take(10).every((b) => b == 0) &&
      bytes[10] == 255 &&
      bytes[11] == 255) {
    return bytes.sublist(12);
  }
  return bytes;
}

({Uint8List bytes, int prefix}) _subnet(String type, String value) {
  final parts = value.split('/');
  final ip = _address(parts.first, unmap: type == 'ip');
  if (type == 'ip' && parts.length == 1) {
    return (bytes: ip, prefix: ip.length * 8);
  }
  if (type == 'cidr' &&
      parts.length == 2 &&
      RegExp(r'^\d{1,3}$').hasMatch(parts.last)) {
    final prefix = int.parse(parts.last);
    if (prefix <= ip.length * 8) return (bytes: ip, prefix: prefix);
  }
  throw FormatException(
    type == 'cidr'
        ? 'Укажите сеть с длиной префикса, например 192.0.2.0/24.'
        : 'Укажите один IP-адрес без префикса.',
  );
}

(int, int) _ports(String value) {
  if (RegExp(r'^\d{1,5}(-\d{1,5})?$').hasMatch(value)) {
    final parts = value.split('-');
    final from = int.parse(parts.first), to = int.parse(parts.last);
    if (from >= 1 && from <= to && to <= 65535) return (from, to);
  }
  throw const FormatException(
    'Введите порт 1–65535 или диапазон, например 1000-1100.',
  );
}

RouteRule validateRouteRule(
  Object? raw, {
  required bool android,
  RouteCatalog catalog = const {},
  bool stored = false,
}) {
  if (raw is! Map ||
      raw.length != 3 ||
      !routeTypes.containsKey(raw['type']) ||
      !routeActions.containsKey(raw['action']) ||
      raw['value'] is! String) {
    throw const FormatException(
      'Для правила нужны только тип, действие и значение.',
    );
  }
  final type = raw['type'] as String;
  final source = raw['value'] as String;
  var value = source.trim();
  if (value.isEmpty ||
      utf8.encode(value).length > 1024 ||
      _unsafeText.hasMatch(source)) {
    throw const FormatException('Введите одно значение длиной до 1024 байт.');
  }
  switch (type) {
    case 'domain':
      value = _domain(value);
    case 'ip':
    case 'cidr':
      _subnet(type, value);
    case 'port':
      _ports(value);
    case 'protocol':
      value = value.toLowerCase();
      if (!routeProtocols.contains(value)) {
        throw const FormatException(
          'Неизвестный протокол. DNS перехватывается до правил.',
        );
      }
    case 'process':
      if (android) {
        throw const FormatException('Правила процессов недоступны на Android.');
      }
      if (!_validProcess(value)) {
        throw const FormatException(
          'Введите имя процесса или абсолютный путь Linux без аргументов.',
        );
      }
    case 'geoip':
    case 'geosite':
      if (!_catalogId.hasMatch(value)) {
        throw const FormatException('Некорректный идентификатор геобазы.');
      }
      if (!stored && !(catalog[type]?.contains(value) ?? false)) {
        throw FormatException(
          'Установите проверенный набор ${routeTypes[type]} «$value».',
        );
      }
  }
  return {'type': type, 'action': raw['action'] as String, 'value': value};
}

// Compile each criterion once. Warnings only claim full coverage, never
// partial overlap or a guessed relationship between a domain and an IP.
class _Criterion {
  _Criterion(this.type, this.value);
  _Criterion.rule(RouteRule rule) : this(rule['type']!, rule['value']!);
  final String type, value;
  late final network = _subnet(type, value);
  late final ports = _ports(value);

  bool covers(_Criterion other) {
    if (type == 'ip' || type == 'cidr') {
      if (other.type != 'ip' && other.type != 'cidr') return false;
      final a = network, b = other.network;
      if (a.bytes.length != b.bytes.length || a.prefix > b.prefix) return false;
      for (var i = 0; i * 8 < a.prefix; i++) {
        final shift = (8 - a.prefix + i * 8).clamp(0, 8);
        if ((a.bytes[i] >> shift) != (b.bytes[i] >> shift)) return false;
      }
      return true;
    }
    if (type != other.type) return false;
    return switch (type) {
      'domain' => other.value == value || other.value.endsWith('.$value'),
      'port' => ports.$1 <= other.ports.$1 && ports.$2 >= other.ports.$2,
      _ => value == other.value,
    };
  }
}

List<String?> routeWarnings(List<RouteRule> rules) {
  final criteria = rules.map(_Criterion.rule).toList();
  return List.generate(rules.length, (i) {
    for (var j = 0; j < i; j++) {
      if (criteria[j].covers(criteria[i])) {
        if (rules[j]['action'] == rules[i]['action'] &&
            criteria[i].covers(criteria[j])) {
          return 'Дубликат правила №${j + 1}';
        }
        return 'Не сработает. Правило №${j + 1} совпадёт раньше.';
      }
    }
    return null;
  });
}

String previewRoute(
  List<RouteRule> rules, {
  String domain = '',
  String ip = '',
  String port = '',
  String transport = '',
  String protocol = '',
  String process = '',
  String exclusions = '',
}) {
  final probes = <_Criterion>[];
  for (final entry in [
    ('domain', domain),
    ('ip', ip),
    ('port', port),
    ('protocol', transport),
    ('protocol', protocol),
    ('process', process),
  ]) {
    if (entry.$2.trim().isEmpty) continue;
    if (entry.$1 == 'port' && entry.$2.contains('-')) {
      throw const FormatException('Для проверки укажите один порт.');
    }
    probes.add(
      _Criterion.rule(
        validateRouteRule({
          'type': entry.$1,
          'value': entry.$2,
          'action': 'proxy',
        }, android: false),
      ),
    );
  }
  if (probes.isEmpty) {
    throw const FormatException('Укажите хотя бы один параметр соединения.');
  }
  for (final (index, rule) in rules.indexed) {
    final type = rule['type'];
    if (type == 'geoip' && ip.isNotEmpty ||
        type == 'geosite' && domain.isNotEmpty) {
      return 'Результат зависит от набора в правиле №${index + 1}. Симуляция не читает содержимое геобаз.';
    }
    if (probes.any(_Criterion.rule(rule).covers)) {
      return 'Правило №${index + 1} · ${routeActions[rule['action']]}';
    }
  }
  for (final part in exclusions.split(RegExp(r'[,\n]'))) {
    final value = part.trim();
    if (value.isEmpty) continue;
    final criterion = _Criterion.rule(
      validateRouteRule({
        'type': value.contains('/') ? 'cidr' : 'domain',
        'value': value,
        'action': 'direct',
      }, android: false),
    );
    if (probes.any(criterion.covers)) return 'Прямое исключение · Напрямую';
  }
  return 'Совпадений нет · Через прокси';
}
