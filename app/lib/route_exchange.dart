import 'dart:convert';
import 'dart:io';

import 'route_profiles.dart';
import 'route_rules.dart';

const _limit = 1024 * 1024;
const _groups = {'block': 'Block', 'proxy': 'Proxy', 'direct': 'Direct'};
const _dnsFields = {
  'RemoteDns',
  'DomesticDns',
  'RemoteDNSType',
  'RemoteDNSDomain',
  'RemoteDNSIP',
  'DomesticDNSType',
  'DomesticDNSDomain',
  'DomesticDNSIP',
};
const _geoFields = {'Geoipurl', 'Geositeurl'};
final _header = RegExp(r'^routing:[ \t]*', caseSensitive: false);
final _link = RegExp(r'^(happ|incy)?://routing/(?:add|onadd)/');
final _lists = {
  for (final prefix in _groups.values)
    for (final suffix in ['Sites', 'Ip']) '$prefix$suffix',
};

Never _orderError() => throw const FormatException(
  'Нельзя сохранить порядок и приоритет правил. Используйте формат Velum.',
);

void _checkSize(String text) {
  if (text.length > _limit || utf8.encode(text).length > _limit) {
    throw const FormatException('Профиль больше 1 МБ.');
  }
}

// A deep link is only an envelope for manually imported data. Never follow
// URLs, run activation commands, or allow URI decoding to change the payload.
String _decode(String encoded) {
  try {
    if (!RegExp(r'^[A-Za-z0-9+/_-]+={0,2}$').hasMatch(encoded)) {
      throw const FormatException();
    }
    final bytes = base64.decode(base64.normalize(encoded));
    final standard = base64.encode(bytes);
    final url = standard.replaceAll('+', '-').replaceAll('/', '_');
    if (encoded != standard &&
        encoded != url &&
        encoded != standard.replaceAll('=', '') &&
        encoded != url.replaceAll('=', '')) {
      throw const FormatException();
    }
    return utf8.decode(bytes);
  } on FormatException {
    throw const FormatException(
      'Вставьте JSON или ссылку Happ/INCY с профилем в Base64. Загрузка по URL недоступна.',
    );
  }
}

Map<String, dynamic> _readObject(String text) {
  // The VM visits every property before collapsing repeated keys into a map.
  var duplicates = 0;
  final Object? decoded;
  try {
    decoded = jsonDecode(
      text,
      reviver: (key, value) {
        // A lone surrogate in a JSON escape would change the process
        // name when encoded as UTF-8. Valid pairs form a single rune.
        if (value is String &&
            value.runes.any((r) => r >= 0xd800 && r <= 0xdfff)) {
          throw const FormatException();
        }
        if (key is String) duplicates++;
        if (value is Map) duplicates -= value.length;
        return value;
      },
    );
  } on FormatException {
    throw const FormatException('Проверьте синтаксис JSON.');
  }
  if (duplicates != 0) {
    throw const FormatException(
      'Импорт отменён. В JSON есть повторяющиеся поля.',
    );
  }
  if (decoded is! Map<String, dynamic>) {
    throw const FormatException('Нужен один JSON-профиль маршрутизации.');
  }
  return decoded;
}

Uri? _httpsUrl(Object? value) {
  if (value is! String || !value.startsWith('https://')) return null;
  final uri = Uri.tryParse(value);
  if (uri == null ||
      uri.host.isEmpty ||
      uri.authority.contains('@') ||
      uri.hasQuery ||
      uri.hasFragment ||
      uri.path.isEmpty) {
    return null;
  }
  return uri;
}

// Uri normalizes escaped host labels, backslashes and dot segments. Compare
// the supplied endpoint before relying on its host for DnsHosts or INCY.
Uri? _resolverUrl(Object? value, {String? requiredPath}) {
  final uri = _httpsUrl(value);
  if (uri == null || value is! String) return null;
  const start = 'https://'.length;
  final slash = value.indexOf('/', start);
  if (slash < 0 ||
      requiredPath != null && value.substring(slash) != requiredPath) {
    return null;
  }
  final authority = value.substring(start, slash).toLowerCase();
  if (authority != uri.authority && authority != '${uri.host}:443') {
    return null;
  }
  return uri;
}

// Uri accepts IP literals and escapes invalid characters in a host. The
// clipboard formats carry a DNS name here and its address in a separate field.
final _hostLabel = RegExp(r'^[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?$');

String? _dnsName(String host) {
  final name = host.endsWith('.') ? host.substring(0, host.length - 1) : host;
  if (name.length > 253 ||
      RegExp(r'^[0-9.]+$').hasMatch(name) ||
      !name.split('.').every(_hostLabel.hasMatch)) {
    return null;
  }
  return name;
}

// A native parser can stop at an embedded NUL. InternetAddress.address
// retains the original input, so compare against the parsed octets instead.
InternetAddress? _ipv4(Object? value) {
  if (value is! String || value.length > 15) return null;
  final ip = InternetAddress.tryParse(value);
  return ip != null &&
          ip.type == InternetAddressType.IPv4 &&
          ip.rawAddress.join('.') == value
      ? ip
      : null;
}

// Happ 4.3.0 (318) fills in two DoH resolvers, their host overrides and two
// geofile URLs even for a rules-only link. Only recognize that complete shape.
// These fields are inert. Never fetch, display, or persist their values.
bool _happClipboardSettings(Map<String, dynamic> data) {
  final updated = data['LastUpdated'];
  final hosts = data['DnsHosts'];
  if (updated is! int ||
      updated < 0 ||
      updated > 9999999999 ||
      hosts is! Map ||
      hosts.length != 2 ||
      data['FakeDNS'] != 'false' ||
      data['GlobalProxy'] != 'true' ||
      !data.containsKey('RouteOrder') ||
      data.containsKey('RemoteDns') ||
      data.containsKey('DomesticDns') ||
      data.containsKey('UseChunkFiles')) {
    return false;
  }
  final names = <String>{};
  for (final prefix in ['Remote', 'Domestic']) {
    final host = _resolverUrl(data['${prefix}DNSDomain'])?.host;
    final name = host == null ? null : _dnsName(host);
    final ip = data['${prefix}DNSIP'];
    if (data['${prefix}DNSType'] != 'DoH' ||
        name == null ||
        !names.add(name) ||
        _ipv4(ip) == null ||
        hosts[host] != ip) {
      return false;
    }
  }
  return _geoFields.every((key) => _httpsUrl(data[key]) != null);
}

const _incyBypass = {'bypassPrivateIPs', 'bypassLocalDNS'};

// Only the offline, editable GLOBAL profile exported by INCY Linux 3.9.10.
// Require every field, including the null subscription and update metadata.
const _incyFixed = <String, Object?>{
  'description': '',
  'type': 'GLOBAL',
  'GlobalProxy': true,
  'FakeDNS': false,
  'DomainStrategy': 'AsIs',
  'RouteOrder': 'block-proxy-direct',
  'RemoteDNSType': 'DoH',
  'DomesticDNSType': 'DoU',
  'DomesticDNSDomain': '',
  'LastUpdated': null,
  'GeoipHash': null,
  'GeositeHash': null,
  'UseChunkFiles': false,
  'bypassLocalDNS': false,
  'isDefault': false,
  'isEditable': true,
  'sortOrder': 0,
  'sourceURL': null,
  'updateInterval': 86400,
  'sourceLastUpdated': null,
  'geoUpdateIntervalHours': null,
  'providerGeoUpdateIntervalHours': null,
  'geoLastChecked': null,
  'providerSubscriptionId': null,
  'providerName': null,
};

bool _incyClipboardSettings(Map<String, dynamic> data) {
  final id = data['id'];
  final created = data['createdAt'];
  final updated = data['updatedAt'];
  final remote = data['RemoteDNSIP'];
  final resolver = _resolverUrl(
    data['RemoteDNSDomain'],
    requiredPath: '/dns-query',
  );
  final domestic = data['DomesticDNSIP'];
  return _incyFixed.entries.every(
        (e) =>
            data[e.key] == e.value && (e.value is! int || data[e.key] is int),
      ) &&
      id is String &&
      RegExp(r'^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$').hasMatch(id) &&
      created is int &&
      created >= 0 &&
      updated is int &&
      updated >= created &&
      data['bypassPrivateIPs'] is bool &&
      [
        'DnsHosts',
        'remoteDnsAddresses',
        'domesticDnsAddresses',
      ].every((key) => data[key] is Map && (data[key] as Map).isEmpty) &&
      _ipv4(remote) != null &&
      _ipv4(domestic) != null &&
      // Both forms of the DoH endpoint use the same path and HTTPS port.
      resolver != null &&
      _dnsName(resolver.host) != null &&
      resolver.port == 443 &&
      data['RemoteDns'] == 'https://$remote/dns-query' &&
      data['DomesticDns'] == domestic &&
      _geoFields.every((key) => _httpsUrl(data[key]) != null);
}

enum RoutingReview { happ, incy, incyWithPrivateBypass }

typedef RoutingImportPreview = ({RouteProfile profile, RoutingReview? review});

/// Noninteractive imports (including feed refreshes) never drop DNS settings.
RouteProfile importRouting(
  String text, {
  required bool android,
  RouteCatalog catalog = const {},
  bool requireExplicitBypass = false,
}) {
  final preview = previewRoutingImport(
    text,
    android: android,
    catalog: catalog,
    requireExplicitBypass: requireExplicitBypass,
  );
  if (preview.review != null) {
    throw const FormatException(
      'В профиле есть настройки DNS и геобаз. Чтобы перенести только правила, импортируйте профиль вручную.',
    );
  }
  return preview.profile;
}

/// Only manual paste can offer a rules-only copy after explicit review.
RoutingImportPreview previewRoutingImport(
  String text, {
  required bool android,
  RouteCatalog catalog = const {},
  bool requireExplicitBypass = false,
}) {
  _checkSize(text);
  final source = text.trim();
  final header = _header.firstMatch(source);
  final input = source.substring(header?.end ?? 0);
  if (header != null &&
      (input.isEmpty ||
          input.contains(RegExp(r'[\r\n]')) ||
          input.startsWith('{'))) {
    throw const FormatException(
      'Нужна одна строка routing с Base64 или ссылкой на профиль.',
    );
  }
  if (input == 'off' ||
      RegExp(r'^(happ|incy)?://routing/off$').hasMatch(input)) {
    throw const FormatException(
      'Команда отключения маршрутизации не содержит профиля.',
    );
  }
  final link = _link.firstMatch(input);
  final plain = input.startsWith('{');
  final data = _readObject(
    plain ? input : _decode(input.substring(link?.end ?? 0)),
  );
  if (plain && data['format'] == 'velum-routing') {
    return (
      profile: RouteProfile.import(input, android: android, catalog: catalog),
      review: null,
    );
  }

  // INCY also accepts the legacy ://routing/add/ and ://routing/onadd/.
  // A raw Base64 header has no client identity, so use no implicit defaults.
  final scheme = link == null ? null : link.group(1) ?? 'incy';
  final incyClipboard = plain && data.containsKey('id');
  final happ =
      !incyClipboard &&
      (scheme == 'happ' || scheme == null && data.containsKey('RouteOrder'));
  final allowed = {
    'Name',
    'GlobalProxy',
    'DomainStrategy',
    'DnsHosts',
    'FakeDNS',
    if (happ || incyClipboard) 'RouteOrder',
    if (!happ) ..._incyBypass,
    if (incyClipboard) ...{
      ..._incyFixed.keys,
      'id',
      'createdAt',
      'updatedAt',
      'remoteDnsAddresses',
      'domesticDnsAddresses',
    },
    'LastUpdated',
    'UseChunkFiles',
    ..._dnsFields,
    ..._geoFields,
    ..._lists,
  };
  if (!data.keys.every(allowed.contains)) {
    throw const FormatException(
      'В профиле есть неподдерживаемые поля. Проверьте формат и порядок групп.',
    );
  }
  // A provider proposal must not depend on INCY's implicit exception for
  // private networks, including when a link is reduced to bare Base64.
  final checkBypass =
      _incyBypass.any(data.containsKey) || requireExplicitBypass && !happ;
  RoutingReview? review;
  if (incyClipboard) {
    if (data.length != allowed.length || !_incyClipboardSettings(data)) {
      throw const FormatException(
        'Нужен полный JSON локального профиля INCY 3.9.10 без подписки.',
      );
    }
    review = data['bypassPrivateIPs'] == true
        ? RoutingReview.incyWithPrivateBypass
        : RoutingReview.incy;
  } else if (checkBypass && !_incyBypass.every((key) => data[key] == false)) {
    throw const FormatException(
      'В ссылке INCY укажите оба параметра обхода со значением false.',
    );
  } else if (input.startsWith('happ://routing/add/') &&
      _happClipboardSettings(data)) {
    review = RoutingReview.happ;
  }
  if (review != null) {
    for (final key in {
      ..._dnsFields,
      ..._geoFields,
      'DnsHosts',
      'LastUpdated',
    }) {
      data.remove(key);
    }
  }
  for (final field in _lists) {
    if (!data.containsKey(field)) {
      throw FormatException(
        'Отсутствует список $field. Укажите его явно, даже если он пуст.',
      );
    }
  }
  if (data['GlobalProxy'] != 'true' &&
      !((happ || incyClipboard) && data['GlobalProxy'] == true)) {
    throw const FormatException(
      'Нужен явный GlobalProxy=true. Иначе при отсутствии совпадения возможен прямой маршрут.',
    );
  }
  if (data['DomainStrategy'] != 'AsIs' &&
      !(scheme == 'incy' && !data.containsKey('DomainStrategy'))) {
    throw const FormatException(
      'Поддерживается DomainStrategy=AsIs. Разрешение домена до проверки IP может изменить маршрут.',
    );
  }
  if (data.containsKey('FakeDNS') &&
          data['FakeDNS'] != 'false' &&
          !((happ || incyClipboard) && data['FakeDNS'] == false) ||
      data.containsKey('DnsHosts') &&
          !(data['DnsHosts'] is Map && (data['DnsHosts'] as Map).isEmpty) ||
      _dnsFields.any((field) => data.containsKey(field) && data[field] != '')) {
    throw const FormatException(
      'Настройки DNS, FakeDNS и записи DnsHosts не переносятся. Импорт отменён.',
    );
  }
  if (_geoFields.any((field) => data.containsKey(field) && data[field] != '')) {
    throw const FormatException(
      'Загрузка внешних геобаз при импорте запрещена.',
    );
  }
  // Only metadata about the other client's geofiles. Do not copy its refresh
  // timestamp or chunk preference into a newly exported routing profile.
  final updated = data['LastUpdated'];
  if (data.containsKey('LastUpdated') &&
      (updated is! String ||
          updated.isNotEmpty && !RegExp(r'^[0-9]{1,10}$').hasMatch(updated))) {
    throw const FormatException(
      'LastUpdated должен быть пустой строкой или временем Unix в секундах.',
    );
  }
  if (data.containsKey('UseChunkFiles') && data['UseChunkFiles'] is! bool) {
    throw const FormatException(
      'Поле UseChunkFiles должно быть логическим значением.',
    );
  }

  // Happ documents "Default" for an omitted name. Only an explicit link
  // identifies Happ reliably. Clipboard review still requires every field.
  final name = scheme == 'happ' && review == null && !data.containsKey('Name')
      ? 'Default'
      : routeProfileName(data['Name']);
  final ordered = data.containsKey('RouteOrder');
  final List<String> actions;
  if (ordered) {
    final order = data['RouteOrder'];
    if (order is! String || order.length != 'block-proxy-direct'.length) {
      _orderError();
    }
    actions = order.split('-');
    if (actions.length != 3 || !_groups.keys.every(actions.contains)) {
      _orderError();
    }
  } else {
    // Key order is not a priority mechanism. Retain the supplied order for
    // display only after proving that it cannot affect the routing decision.
    actions = [
      for (final field in data.keys)
        for (final entry in _groups.entries)
          if (field == '${entry.value}Ip') entry.key,
    ];
  }
  final rules = <RouteRule>[];
  for (final action in actions) {
    for (final sites in [true, false]) {
      final field = '${_groups[action]}${sites ? 'Sites' : 'Ip'}';
      final values = data[field];
      if (values is! List || values.length + rules.length > 500) {
        throw const FormatException('Нужны списки суммарно до 500 правил.');
      }
      for (final (index, value) in values.indexed) {
        if (value is! String) {
          throw FormatException(
            'В $field нужна строка в позиции ${index + 1}.',
          );
        }
        if (value.startsWith('geosite:') || value.startsWith('geoip:')) {
          throw const FormatException(
            'Состав внешних геокатегорий может отличаться. Переносите GeoIP и GeoSite в формате Velum.',
          );
        }
        final exact = sites && value.startsWith('full:');
        if (sites && (!happ || !exact && !value.startsWith('domain:'))) {
          throw const FormatException(
            'Для Happ нужен префикс domain: или full:. Для INCY поддержаны только IPv4 и сети IPv4.',
          );
        }
        final rule = _checkedRule({
          'action': action,
          'type': exact
              ? 'domainExact'
              : sites
              ? 'domain'
              : value.contains('/')
              ? 'cidr'
              : 'ip',
          'value': sites ? value.substring(value.indexOf(':') + 1) : value,
        }, android: android);
        rules.add(rule);
      }
    }
  }
  if (!ordered || incyClipboard) _independent(rules);
  // INCY Linux 3.9.10 enabled private bypass on links without either
  // flag. A bare JSON or Base64 payload without RouteOrder could be
  // the same link with its scheme stripped. Check it too.
  if (review == RoutingReview.incyWithPrivateBypass ||
      !happ && !data.containsKey('bypassPrivateIPs')) {
    _checkPrivateBypass(rules);
  }
  return (profile: RouteProfile(name, 'rules', rules), review: review);
}

// Check both narrower and wider CIDRs. These guards never become saved rules.
void _checkPrivateBypass(List<RouteRule> rules) {
  Never conflict() => throw const FormatException(
    'Правило прокси или блокировки пересекается с частной сетью, которую INCY может направить напрямую. Явно отключите обход частных адресов.',
  );
  for (final rule in rules) {
    if (rule['action'] == 'direct') continue;
    final warnings = routeWarnings([
      for (final cidr in [
        '10.0.0.0/8',
        '172.16.0.0/12',
        '192.168.0.0/16',
        '127.0.0.0/8',
        '169.254.0.0/16',
        '100.64.0.0/10',
      ])
        {'action': 'direct', 'type': 'cidr', 'value': cidr},
      rule,
    ], onPartialConflict: (_, _) => conflict());
    if (warnings.last != null) conflict();
  }
}

RouteRule _checkedRule(RouteRule raw, {required bool android}) {
  if (!isDomainRule(raw['type']) &&
      !const {'cidr', 'ip'}.contains(raw['type'])) {
    throw const FormatException(
      'Экспорт этих правил доступен только в формате Velum.',
    );
  }
  final rule = validateRouteRule(raw, android: android);
  final value = rule['value']!;
  final source = raw['value']!;
  if (value != (isDomainRule(rule['type']) ? source.toLowerCase() : source) ||
      source.codeUnits.any((unit) => unit > 127)) {
    throw const FormatException(
      'Используйте значения без пробелов и начальной точки.',
    );
  }
  if (!isDomainRule(rule['type'])) {
    final parts = value.split('/');
    final address = _ipv4(parts.first);
    if (address == null) {
      throw const FormatException(
        'Для обмена с Happ и INCY укажите IPv4 в десятичной записи.',
      );
    }
    if (parts.length == 2) {
      final prefix = int.parse(parts.last);
      final ip = address.rawAddress.fold<int>(0, (n, b) => (n << 8) | b);
      final hostMask = (1 << (32 - prefix)) - 1;
      if (parts.last != '$prefix' || (ip & hostMask) != 0) {
        throw const FormatException(
          'Укажите адрес сети CIDR без битов хоста и ведущих нулей.',
        );
      }
    }
  }
  return rule;
}

// An unordered profile cannot resolve a domain/IP conflict. For a single
// criterion family use the same containment checks as the Velum editor.
void _independent(List<RouteRule> rules) {
  if (rules.map((r) => r['action']).toSet().length < 2) return;
  if (rules.any((r) => isDomainRule(r['type'])) &&
      rules.any((r) => !isDomainRule(r['type']))) {
    _orderError();
  }
  Never ambiguous() => throw const FormatException(
    'Без RouteOrder приоритет пересекающихся правил неизвестен. Используйте формат Velum.',
  );
  final warnings = routeWarnings(
    rules,
    onPartialConflict: (_, _) => ambiguous(),
  );
  if (warnings.any((message) => message != null)) ambiguous();
}

String exportHapp(RouteProfile profile, {bool header = false}) =>
    _export(profile, happ: true, header: header);
String exportIncy(RouteProfile profile, {bool header = false}) =>
    _export(profile, happ: false, header: header);

String _export(
  RouteProfile profile, {
  required bool happ,
  required bool header,
}) {
  if (profile.mode != 'rules' || profile.rules.length > 500) {
    throw const FormatException(
      'Экспортируйте активные правила (до 500) или используйте формат Velum.',
    );
  }
  final name = routeProfileName(profile.name);
  final actions = <String>[];
  final lists = {for (final field in _lists) field: <String>[]};
  for (final raw in profile.rules) {
    final rule = _checkedRule(raw, android: false);
    final action = rule['action']!;
    final prefix = _groups[action]!;
    if (actions.lastOrNull != action) {
      if (actions.contains(action)) _orderError();
      actions.add(action);
    }
    if (isDomainRule(rule['type'])) {
      if (!happ) {
        throw const FormatException(
          'Для INCY поддержаны только IPv4 и сети IPv4.',
        );
      }
      // The wire format groups sites before IPs within each action.
      if (lists['${prefix}Ip']!.isNotEmpty) _orderError();
      final selector = rule['type'] == 'domainExact' ? 'full' : 'domain';
      lists['${prefix}Sites']!.add('$selector:${rule['value']}');
    } else {
      lists['${prefix}Ip']!.add(rule['value']!);
    }
  }
  if (!happ) _independent(profile.rules);
  actions.addAll(_groups.keys.where((action) => !actions.contains(action)));
  final payload = jsonEncode({
    'Name': name,
    'GlobalProxy': 'true',
    'DomainStrategy': 'AsIs',
    'FakeDNS': 'false',
    'DnsHosts': <String, String>{},
    if (happ) 'RouteOrder': actions.join('-'),
    for (final action in actions)
      for (final suffix in ['Sites', 'Ip'])
        '${_groups[action]}$suffix': lists['${_groups[action]}$suffix'],
    if (!happ)
      for (final key in _incyBypass) key: false,
  });
  final bytes = utf8.encode(payload);
  final link = happ
      ? 'happ://routing/add/${base64Url.encode(bytes).replaceAll('=', '')}'
      : 'incy://routing/add/${base64.encode(bytes)}';
  final result = header ? 'routing: $link' : link;
  _checkSize(result);
  return result;
}
