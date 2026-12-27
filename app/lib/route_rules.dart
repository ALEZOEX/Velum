import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

typedef RouteRule = Map<String, String>;
typedef RouteCatalog = Map<String, Set<String>>;

const routeTypes = {
  'domain': 'Домен и поддомены',
  'domainExact': 'Точный домен',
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

bool isDomainRule(String? type) => type == 'domain' || type == 'domainExact';

// Only explicit typed rules may target an entire zone. Keep this list in
// sync with profile/settings.go. Free-form lists and exclusions require dots.
const _singleLabelSuffixes = {
  'ru',
  'su',
  'lan',
  'local',
  'moscow',
  'xn--p1ai',
  'xn--80adxhks',
  'xn--p1acf',
};

String _domain(String type, String value, {required bool allowSingleLabel}) {
  if (allowSingleLabel &&
      !value.contains('.') &&
      value.codeUnits.every((unit) => unit < 128)) {
    final label = value.toLowerCase();
    if (type == 'domain'
        ? _singleLabelSuffixes.contains(label)
        : label == 'localhost') {
      return label;
    }
  }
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
  bool allowSingleLabel = true,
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
    case 'domainExact':
      if (type == 'domainExact' && value.startsWith('.')) {
        throw const FormatException(
          'Введите точный домен без начальной точки.',
        );
      }
      value = _domain(type, value, allowSingleLabel: allowSingleLabel);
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
          'Установите проверенный набор ${routeTypes[type]} «$value» в разделе «Геобазы». '
          'Если набора там нет, запросите совместимый профиль.',
        );
      }
  }
  return {'type': type, 'action': raw['action'] as String, 'value': value};
}

// Compile each criterion once. Never infer a relationship between a domain
// and an IP, or between independently matched attributes of a connection.
class _Criterion {
  _Criterion(this.type, this.value);
  _Criterion.rule(RouteRule rule) : this(rule['type']!, rule['value']!);
  final String type, value;
  late final range = _range(type, value);

  bool covers(_Criterion other) {
    if (range case final a?) {
      final b = other.range;
      return b != null &&
          a.bytes == b.bytes &&
          a.start <= b.start &&
          a.end >= b.end;
    }
    if (type == 'domain' && isDomainRule(other.type)) {
      return other.value == value || other.value.endsWith('.$value');
    }
    if (type != other.type) return false;
    return switch (type) {
      // sing-box compares process_name with the basename of ProcessPath.
      'process' when !value.startsWith('/') =>
        other.value.split('/').last == value,
      _ => value == other.value,
    };
  }
}

// Half-open intervals. Keep ports, IPv4 and IPv6 in separate number spaces.
typedef _Range = ({int bytes, BigInt start, BigInt end});

_Range? _range(String type, String value) {
  if (type == 'port') {
    final (first, last) = _ports(value);
    return (bytes: 0, start: BigInt.from(first), end: BigInt.from(last + 1));
  }
  if (type != 'ip' && type != 'cidr') return null;
  final (:bytes, :prefix) = _subnet(type, value);
  final hostBits = bytes.length * 8 - prefix;
  final ip = bytes.fold(BigInt.zero, (n, byte) => (n << 8) | BigInt.from(byte));
  final start = (ip >> hostBits) << hostBits;
  return (
    bytes: bytes.length,
    start: start,
    end: start + (BigInt.one << hostBits),
  );
}

String _example(int bytes, BigInt value) {
  if (bytes == 0) return 'порта $value';
  final address = Uint8List(bytes);
  for (var i = bytes - 1; i >= 0; i--) {
    address[i] = value.toUnsigned(8).toInt();
    value >>= 8;
  }
  return 'адреса ${InternetAddress.fromRawAddress(address).address}';
}

List<String?> routeWarnings(
  List<RouteRule> rules, {
  void Function(int index, String message)? onPartialConflict,
}) {
  final criteria = rules.map(_Criterion.rule).toList();
  final reachableNames = <int>{};
  // Matching cannot change between adjacent boundaries. Track the first
  // matching row for each segment, at most two boundaries per rule.
  final owners = <int, Map<BigInt, int?>>{};
  for (final range in criteria.map((c) => c.range).nonNulls) {
    final points = owners[range.bytes] ??= {};
    points[range.start] = points[range.end] = null;
  }
  return List.generate(rules.length, (i) {
    final range = criteria[i].range;
    if (range != null) {
      final points = owners[range.bytes]!;
      final earlier = <int>{};
      var reachable = false;
      (int, BigInt)? conflict;
      for (final point in points.keys) {
        if (point < range.start || point >= range.end) continue;
        final owner = points[point];
        if (owner == null) {
          points[point] = i;
          reachable = true;
        } else {
          earlier.add(owner);
          if (rules[owner]['action'] != rules[i]['action'] &&
              (conflict == null || point < conflict.$2)) {
            conflict = (owner, point);
          }
        }
      }
      if (reachable) {
        if (conflict != null) {
          final (owner, point) = conflict;
          onPartialConflict?.call(
            i,
            'Частичное пересечение. Для ${_example(range.bytes, point)} раньше совпадёт правило №${owner + 1} · ${routeActions[rules[owner]['action']]}',
          );
        }
        return null;
      }
      if (earlier.length > 1) {
        final rows = earlier.toList()..sort();
        for (final j in rows) {
          if (range == criteria[j].range &&
              rules[j]['action'] == rules[i]['action']) {
            return 'Дубликат правила №${j + 1}';
          }
        }
        final numbers = rows.take(3).map((j) => '№${j + 1}').join(', ');
        final more = rows.length > 3 ? ' и ещё ${rows.length - 3}' : '';
        return 'Не сработает. Весь диапазон уже покрывают правила $numbers$more.';
      }
    }
    int? narrower;
    for (var j = 0; j < i; j++) {
      if (criteria[j].covers(criteria[i])) {
        if (rules[j]['action'] == rules[i]['action'] &&
            criteria[i].covers(criteria[j])) {
          return 'Дубликат правила №${j + 1}';
        }
        return 'Не сработает. Раньше совпадёт правило №${j + 1} · ${routeActions[rules[j]['action']]}';
      }
      if ((criteria[i].type == 'domain' || criteria[i].type == 'process') &&
          narrower == null &&
          reachableNames.contains(j) &&
          rules[j]['action'] != rules[i]['action'] &&
          criteria[i].covers(criteria[j])) {
        narrower = j;
      }
    }
    if (isDomainRule(criteria[i].type) || criteria[i].type == 'process') {
      reachableNames.add(i);
    }
    if (narrower != null) {
      final scope = criteria[i].type == 'process'
          ? 'Для отдельных путей'
          : 'Для части имён';
      onPartialConflict?.call(
        i,
        'Частичное пересечение. $scope раньше совпадёт правило №${narrower + 1} · ${routeActions[rules[narrower]['action']]}',
      );
    }
    return null;
  });
}

// Probing the suffix itself is an exact lookup, even though saving it
// as an exact rule is unsupported.
_Criterion _domainProbe(String domain) {
  final suffix = _singleLabelSuffixes.contains(domain.trim().toLowerCase());
  final rule = validateRouteRule({
    'type': suffix ? 'domain' : 'domainExact',
    'action': 'proxy',
    'value': domain,
  }, android: false);
  return _Criterion('domainExact', rule['value']!);
}

// Mirroring profile.BuildConfigWithOutbound, only domain and GeoSite rows
// participate in hijacked DNS. An OS routing exclusion is not a DNS rule.
String previewDns(List<RouteRule> rules, String domain) {
  final query = _domainProbe(domain);
  for (final (index, rule) in rules.indexed) {
    final number = index + 1;
    if (rule['type'] == 'geosite') {
      return 'DNS · нужен GeoSite «${rule['value']}» из правила №$number. '
          'Симуляция не читает содержимое базы.';
    }
    if (!isDomainRule(rule['type']) || !_Criterion.rule(rule).covers(query)) {
      continue;
    }
    final path = switch (rule['action']) {
      'proxy' => 'через прокси',
      'direct' => 'прямой резолвер',
      'block' => 'отказ без запроса к резолверу',
      _ => throw const FormatException('Неизвестное действие правила DNS.'),
    };
    return 'DNS · $path по правилу №$number (${rule['value']}).';
  }
  return 'DNS · через прокси по умолчанию. Прямые исключения не меняют DNS.';
}

// When the first matching rule is certain, onMatch receives its index and
// then the indices of other conditions satisfied by the supplied probe.
String previewRoute(
  List<RouteRule> rules, {
  String domain = '',
  String ip = '',
  String port = '',
  String transport = '',
  String protocol = '',
  String process = '',
  String exclusions = '',
  void Function(int index)? onMatch,
}) {
  final probes = <_Criterion>[
    if (domain.trim().isNotEmpty) _domainProbe(domain),
  ];
  for (final entry in [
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
  String? missingField(_Criterion criterion) => switch (criterion.type) {
    'domain' || 'domainExact' when domain.trim().isEmpty => 'домен',
    'ip' || 'cidr' when ip.trim().isEmpty => 'IP-адрес',
    'port' when port.trim().isEmpty => 'порт',
    'protocol' when const {'tcp', 'udp'}.contains(criterion.value) =>
      transport.trim().isEmpty ? 'транспорт' : null,
    'protocol' when protocol.trim().isEmpty => 'протокол',
    'process' when process.trim().isEmpty => 'процесс',
    'process'
        when !process.trim().startsWith('/') &&
            criterion.value.endsWith('/${process.trim()}') =>
      'полный путь к процессу',
    _ => null,
  };

  // An untested earlier rule can win. Keep its first occurrence per action
  // so an uncertain rule number need not hide a certain routing decision.
  final pending = <String, String>{};
  // ApplyExclusions appends direct rules after the profile. A missing field
  // cannot make a fully shadowed rule win, including a direct exclusion.
  late final directRules = [
    for (final value in exclusions.split(RegExp(r'[,\n]')).map((s) => s.trim()))
      if (value.isNotEmpty)
        validateRouteRule(
          {
            'type': value.contains('/') ? 'cidr' : 'domain',
            'value': value,
            'action': 'direct',
          },
          android: false,
          allowSingleLabel: false,
        ),
  ];
  late final warnings = routeWarnings([...rules, ...directRules]);
  String result(String action, String exact, String partial) {
    if (pending.isEmpty) return exact;
    final conflict = pending.entries.where((e) => e.key != action).firstOrNull;
    if (conflict != null) {
      return 'Маршрут не определён. ${conflict.value}\n$partial';
    }
    return '${routeActions[action]}. Первое совпадение не определено. '
        '${pending.values.first}\n$partial';
  }

  for (final (index, rule) in rules.indexed) {
    final criterion = _Criterion.rule(rule);
    final action = rule['action']!;
    final number = index + 1;
    if (pending.isNotEmpty && warnings[index] != null) continue;
    if (criterion.type == 'geoip' || criterion.type == 'geosite') {
      pending[action] ??=
          'Правило №$number использует ${routeTypes[criterion.type]}. '
          'Симуляция не читает содержимое геобаз.';
    } else if (missingField(criterion) case final field?) {
      pending[action] ??= 'Для правила №$number укажите $field.';
    } else if (probes.any(criterion.covers)) {
      if (onMatch != null && pending.isEmpty) {
        onMatch(index);
        // Later conditions explain overlaps only. Missing fields and geobases
        // cannot affect this decision and never count as confirmed matches.
        for (var i = index + 1; i < rules.length; i++) {
          if (probes.any(_Criterion.rule(rules[i]).covers)) onMatch(i);
        }
      }
      return result(
        action,
        'Правило №$number · ${routeActions[action]}',
        'По заполненным полям совпало правило №$number.',
      );
    }
  }
  for (final (index, rule) in directRules.indexed) {
    final criterion = _Criterion.rule(rule);
    if (missingField(criterion) case final field?) {
      if (pending.isNotEmpty && warnings[rules.length + index] != null) {
        continue;
      }
      pending['direct'] ??= 'Для проверки прямого исключения укажите $field.';
    } else if (probes.any(criterion.covers)) {
      return result(
        'direct',
        'Прямое исключение · Напрямую',
        'По заполненным полям совпало прямое исключение.',
      );
    }
  }
  return result(
    'proxy',
    'Совпадений нет · Через прокси',
    'Совпадений нет по заполненным полям.',
  );
}
