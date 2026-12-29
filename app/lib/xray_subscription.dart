import 'dart:collection';
import 'dart:convert';

import 'package:characters/characters.dart' show StringCharacters;
import 'package:crypto/crypto.dart' show sha256;

import 'models.dart' show Profile, stableId, safeAutoTitle;
import 'unique_json.dart';

const _limit = 500;
// Bound validation work even when every aggregate repeats the same nodes.
const _candidateLimit = 2000;
const _countError = FormatException('Допустимо от 1 до $_limit профилей.');

/// Reject repeated properties before choosing a subscription format.
Object? decodeSubscriptionJson(String input) => decodeUniqueJson(
  input,
  invalidMessage: 'Подписка содержит повреждённый JSON.',
);

List<String> xrayLinks(String input) =>
    xrayLinksFromJson(decodeSubscriptionJson(input));

/// Extract only self-contained VLESS transports. Remote JSON
/// must never become the configuration of a local or privileged VPN process.
List<String> xrayLinksFromJson(Object? decoded) =>
    _xrayLinks(decoded, serversOnly: false).links;

/// This is a separate, opt-in import mode for providers which only include
/// aggregated nodes in full configs. Only validated transports ever leave it.
({List<String> links, int autoGroups}) xrayServersFromJson(Object? decoded) {
  final details = xraySubscriptionDetails(decoded);
  return (links: details.links, autoGroups: details.autoGroups);
}

/// Hash the exact generated URI bytes except the display fragment.
String subscriptionTransportDigest(String uri) =>
    sha256.convert(utf8.encode(_transport(uri))).toString();

String _transport(String uri) {
  final fragment = uri.indexOf('#');
  return fragment < 0 ? uri : uri.substring(0, fragment);
}

typedef XraySubscriptionMetadata = ({
  List<String> links,
  int autoGroups,
  Set<String> autoTransports,
  String autoTitle,
});

/// Only one supported leastPing group can supply automatic selection.
/// autoGroups retains the legacy count of rows containing selected proxies.
({List<String> links, int autoGroups, Set<String> autoTransports})
xraySubscriptionDetails(Object? decoded) {
  final details = xraySubscriptionMetadata(decoded);
  return (
    links: details.links,
    autoGroups: details.autoGroups,
    autoTransports: details.autoTransports,
  );
}

XraySubscriptionMetadata xraySubscriptionMetadata(Object? decoded) =>
    _xrayLinks(decoded, serversOnly: true);

XraySubscriptionMetadata _xrayLinks(Object? decoded, {required bool serversOnly}) {
  var autoTitle = '';
  final rows = decoded is List ? decoded : [decoded];
  if (rows.isEmpty || rows.length > _limit) throw _countError;
  final links = <_SourceLink>[];
  final candidates = <_SourceLink>[];
  var autoGroups = 0;
  var balancer = _Balancer.none;
  for (final (index, row) in rows.indexed) {
    try {
      if (serversOnly) {
        final group = _serverRecord(row as _Object);
        if (group.candidates.isNotEmpty) autoGroups++;
        // Even a second empty or unsupported group makes selection ambiguous.
        if (group.balancer != _Balancer.none) {
          autoTitle = group.autoTitle;
          balancer = balancer == _Balancer.none
              ? group.balancer
              : _Balancer.unsupported;
        }
        links.addAll(group.links);
        candidates.addAll(group.candidates);
      } else {
        links.addAll(
          _recordLinks(row as _Object).take(_limit + 1 - links.length),
        );
      }
    } on _RecordIssue catch (issue) {
      throw FormatException(
        'Импорт отменён. JSON-профиль ${index + 1} из ${rows.length} содержит ${issue.reason}',
      );
    } catch (_) {
      // Type errors and URI parser messages can include passwords or keys.
      final supported = serversOnly ? 'TCP, gRPC или XHTTP' : 'TCP или XHTTP';
      throw FormatException(
        'Импорт отменён. JSON-профиль ${index + 1} из ${rows.length} содержит неизвестные или несовместимые настройки. Поддерживаются независимые VLESS $supported с TLS либо Reality.',
      );
    }
    if (links.length > _limit || candidates.length > _candidateLimit) {
      throw _countError;
    }
  }
  if (candidates.isNotEmpty) {
    // Auto groups commonly repeat the same credentials under generated tags.
    // Prefer named, standalone rows regardless of feed order. Only remove the
    // display label from a canonical URI, never its SNI, path or credentials.
    String transport(_SourceLink source) => _transport(source.uri);
    final seen = links.map(transport).toSet();
    for (final candidate in candidates) {
      if (seen.add(transport(candidate))) links.add(candidate);
    }
    if (links.length > _limit) throw _countError;
  }
  return (
    links: _distinguishGroups(links),
    autoGroups: autoGroups,
    autoTitle: balancer == _Balancer.leastPing && candidates.isNotEmpty
        ? autoTitle
        : '',
    autoTransports: {
      if (balancer == _Balancer.leastPing)
        for (final candidate in candidates)
          subscriptionTransportDigest(candidate.uri),
    },
  );
}

typedef _SourceLink = ({
  String uri,
  String group,
  String tag,
  List<String> names,
});
typedef _GroupLink = ({String uri, String group, String tag, String subtitle});

// Refine only still-ambiguous entries at each level. A common outbound
// remark such as "TCP" can hide the actual region in a name or tag.
List<_GroupLink> _resolveSubtitles(List<_SourceLink> sources) {
  final links = [
    for (final s in sources)
      // An anonymous group's tag and a bare record's title can
      // produce the exact same URI. Compare their alternate names too.
      (
        uri: s.uri,
        group: s.group.isEmpty ? s.tag : s.group,
        tag: s.group.isEmpty ? '' : s.tag,
        subtitle: '',
      ),
  ];
  for (var level = 0; ; level++) {
    final variants = <_GroupLink, Set<String>>{};
    for (final (i, source) in sources.indexed) {
      if (level >= source.names.length) continue;
      (variants[links[i]] ??= {}).add(source.names[level]);
    }
    if (variants.isEmpty) return links;
    for (final (i, source) in sources.indexed) {
      final link = links[i];
      if (level >= source.names.length || variants[link]!.length < 2) continue;
      if (source.names[level].isEmpty) continue;
      final name = _text(source.names[level]);
      _require(name.length <= 200);
      links[i] = (
        uri: link.uri,
        group: link.group,
        tag: link.tag,
        // _text rejects NUL, so a literal separator cannot merge two paths.
        subtitle: link.subtitle.isEmpty ? name : '${link.subtitle}\x00$name',
      );
    }
  }
}

// Two independently valid names can overflow the saved title on refresh.
// Leave space for the separator and a collision suffix up to " (500)".
String _compactPart(String value) {
  if (value.length <= 95) return value;
  final suffix = '…${stableId(value)}';
  final prefix = StringBuffer();
  for (final cluster in value.characters) {
    if (prefix.length + cluster.length + suffix.length > 95) break;
    prefix.write(cluster);
  }
  return '$prefix$suffix';
}

// Tags are local to each Xray configuration. Qualify only those reused
// across named groups, keeping legacy URIs for unambiguous records.
List<String> _distinguishGroups(List<_SourceLink> sources) {
  final groups = <String, Set<String>>{};
  final singles = <String>{};
  for (final link in sources) {
    if (link.tag.isNotEmpty) {
      (groups[link.tag] ??= {}).add(link.group);
    } else {
      singles.add(link.uri);
    }
  }
  final links = _resolveSubtitles(sources);
  final reserved = links.map((link) => link.uri).toSet();
  final renamed = <_GroupLink, String>{};
  // A generated label can match a literal tag or another generated label.
  // Reserve literal names first and resolve such ties in stable order.
  final collisions =
      links
          .where(
            (link) =>
                link.subtitle.isNotEmpty ||
                link.group.isNotEmpty &&
                    link.tag.isNotEmpty &&
                    (groups[link.tag]!.length > 1 ||
                        singles.contains(link.uri)),
          )
          .toSet()
          .toList()
        ..sort((a, b) {
          final order = a.uri.compareTo(b.uri);
          if (order != 0) return order;
          final group = a.group.compareTo(b.group);
          return group != 0 ? group : a.subtitle.compareTo(b.subtitle);
        });
  for (final link in collisions) {
    final uri = Uri.parse(link.uri);
    final tag = [
      if (link.tag.isNotEmpty) link.tag,
      if (link.subtitle.isNotEmpty) link.subtitle.replaceAll('\x00', ' · '),
    ].join(' · ');
    var label = link.group.isEmpty ? tag : '${link.group} · $tag';
    for (var n = 1; ; n++) {
      final suffix = n == 1 ? '' : ' ($n)';
      if (label.length + suffix.length > 200) {
        if (link.group.length > 200) {
          throw const FormatException('Имя группы длиннее 200 символов.');
        }
        label = link.group.isEmpty
            ? _compactPart(tag)
            : '${_compactPart(link.group)} · ${_compactPart(tag)}';
      }
      final name = '$label$suffix';
      final candidate = uri
          .replace(fragment: Uri.encodeComponent(name))
          .toString();
      if (reserved.add(candidate)) {
        renamed[link] = candidate;
        break;
      }
    }
  }
  return [for (final link in links) renamed[link] ?? link.uri];
}

enum _RecordIssue implements Exception {
  inbounds('неподдерживаемые настройки входящих подключений Xray.'),
  routing('неподдерживаемые настройки маршрутизации Xray.'),
  dns('настройки DNS Xray, которые Velum не импортирует.'),
  policy('неподдерживаемую политику Xray.'),
  unknown('неизвестные или повторяющиеся разделы верхнего уровня Xray.');

  const _RecordIssue(this.reason);
  final String reason;
}

/// Stored errors may include provider data. Rebuild only recognized messages.
String? safeXrayFailure(String error) {
  final match = RegExp(
    r'^Импорт отменён\. JSON-профиль (\d{1,3} из \d{1,3}) содержит ',
  ).firstMatch(error);
  if (match == null) return null;
  final suffix = error.substring(match.end);
  for (final issue in _RecordIssue.values) {
    if (suffix == issue.reason) {
      return 'JSON-профиль ${match[1]} содержит ${issue.reason}';
    }
  }
  return 'JSON-профиль ${match[1]} несовместим с Velum.';
}

typedef _Object = Map<String, dynamic>;

void _require(bool valid) {
  if (!valid) throw const FormatException();
}

// Xray decodes these JSON objects into Go structs case-insensitively.
// Reject collisions before canonicalizing so no TLS setting can be hidden.
_Object _fields(Object? object, String keys) {
  final names = {for (final key in keys.split(' ')) key.toLowerCase(): key};
  final result = <String, dynamic>{};
  for (final entry in (object as _Object).entries) {
    final key = names[entry.key.toLowerCase()];
    _require(key != null && !result.containsKey(key));
    result[key!] = entry.value;
  }
  return result;
}

String _text(Object? value) {
  final text = (value ?? '') as String;
  _require(!text.contains(RegExp(r'[\x00-\x1f\x7f]')));
  return text;
}

const _outboundKeys =
    'tag remarks name protocol settings streamSettings mux targetStrategy';

_Object _recordFields(_Object raw) {
  final _Object record;
  try {
    record = _fields(
      raw,
      'remarks name outbounds log inbounds routing dns policy',
    );
  } on FormatException {
    throw _RecordIssue.unknown;
  }
  if (record.containsKey('dns')) throw _RecordIssue.dns;
  if (record.containsKey('policy')) throw _RecordIssue.policy;
  // Empty lists add neither listeners nor rules selecting an outbound.
  if (record.containsKey('inbounds')) {
    final inbounds = record['inbounds'];
    if (inbounds is! List || inbounds.isNotEmpty) throw _RecordIssue.inbounds;
  }
  if (record.containsKey('routing')) {
    final routing = record['routing'];
    if (routing is! _Object ||
        routing.length != 1 ||
        routing.keys.single.toLowerCase() != 'rules') {
      throw _RecordIssue.routing;
    }
    final rules = routing.values.single;
    if (rules is! List || rules.isNotEmpty) throw _RecordIssue.routing;
  }
  return record;
}

enum _Balancer { none, unsupported, leastPing }

// Balancer metadata is optional. Ambiguous case variants cannot authorize
// selection, but must not prevent validation of independent transports.
Object? _field(_Object object, String name) {
  Object? result;
  var found = false;
  for (final entry in object.entries) {
    if (entry.key.toLowerCase() != name) continue;
    if (found) return null;
    result = entry.value;
    found = true;
  }
  return result;
}

bool _validSelectorText(Object? value) =>
    value is String &&
    value.trim().isNotEmpty &&
    !value.contains(RegExp(r'[\x00-\x1f\x7f]')) &&
    !value.runes.any((r) => r >= 0xd800 && r <= 0xdfff);

List<String>? _selectors(_Object group) {
  final values = _field(group, 'selector');
  if (values is! List || values.isEmpty) return null;
  if (!values.every(_validSelectorText)) return null;
  return values.cast<String>();
}

/// Xray accepts both a comma-separated network and a JSON array.
bool coversTcpAndUdp(Object? network) => switch (network) {
  'tcp,udp' || 'udp,tcp' || ['tcp', 'udp'] || ['udp', 'tcp'] => true,
  _ => false,
};

bool _leastPing(_Object routing, _Object group) {
  final strategy = _field(group, 'strategy');
  if (strategy is! _Object || _field(strategy, 'type') != 'leastPing') {
    return false;
  }
  final tag = _field(group, 'tag');
  if (!routing.keys.any((key) => key.toLowerCase() == 'rules')) {
    return !group.keys.any((key) => key.toLowerCase() == 'tag') ||
        _validSelectorText(tag);
  }
  final rules = _field(routing, 'rules');
  if (!_validSelectorText(tag) || rules is! List || rules.isEmpty) return false;
  final last = rules.last;
  if (last is! _Object) return false;
  // A domain, port or other restriction is not a general fallback rule.
  try {
    final rule = _fields(last, 'type network balancerTag');
    return (!rule.containsKey('type') || rule['type'] == 'field') &&
        rule['balancerTag'] == tag &&
        coversTcpAndUdp(rule['network']);
  } on FormatException {
    return false;
  }
}

/// Never merge remote routing, listeners, DNS or health check URLs into
/// Velum. Only consider a balancer's nodes as copies of standalone servers.
({
  List<_SourceLink> candidates,
  List<_SourceLink> links,
  _Balancer balancer,
  String autoTitle,
})
_serverRecord(_Object raw) {
  if (!raw.keys.any((key) => key.toLowerCase() == 'outbounds')) {
    return (
      autoTitle: '',
      candidates: [],
      balancer: _Balancer.none,
      links: [_sourceLink(_fields(raw, _outboundKeys), fullXray: true)],
    );
  }
  final record = _fields(
    raw,
    'remarks name outbounds log inbounds routing dns policy stats observatory burstObservatory',
  );
  final outbounds = record['outbounds'] as List;
  _require(outbounds.isNotEmpty && outbounds.length <= _limit + 3);
  final routing = record['routing'] as _Object?;
  // A well-formed but unsupported policy can be reported separately. A broken
  // rule list is a malformed profile, even if its transports could be read.
  if (routing != null) {
    for (final field in routing.entries) {
      if (field.key.toLowerCase() != 'rules') continue;
      final rules = field.value;
      if (rules is! List || rules.any((rule) => rule is! _Object)) {
        throw _RecordIssue.routing;
      }
    }
  }
  final balancers = routing?.entries
      .where((e) => e.key.toLowerCase() == 'balancers')
      .map((e) => e.value)
      .toList();
  _require(balancers == null || balancers.length <= 1);
  final groups = balancers?.firstOrNull as List?;
  final balanced = groups != null && groups.isNotEmpty;
  final proxies = <_Object>[];
  final tags = <String>{};
  for (final entry in outbounds) {
    final item = _fields(entry, _outboundKeys);
    final tag = _text(item['tag']).trim();
    _require(tag.isEmpty || tags.add(tag));
    if (const ['freedom', 'blackhole', 'dns'].contains(item['protocol'])) {
      continue;
    }
    // Unknown outbound types and unsupported transport settings fail the
    // entire preview so a partial response cannot replace a working list.
    _require(item['protocol'] == 'vless');
    proxies.add(item);
  }
  _require(proxies.isNotEmpty);
  // Xray selectors match case-sensitive prefixes of the original tag.
  // Remove matches once so overlapping selectors cannot multiply work.
  final independent = SplayTreeMap<String, bool>();
  var balancer = balanced ? _Balancer.unsupported : _Balancer.none;
  if (balanced) {
    for (final proxy in proxies) {
      independent[_text(proxy['tag'])] = true;
    }
    for (final group in groups) {
      if (group is! _Object) continue;
      final selectors = _selectors(group);
      if (selectors == null) continue;
      if (groups.length == 1 && _leastPing(routing!, group)) {
        balancer = _Balancer.leastPing;
      }
      for (final prefix in selectors) {
        independent.remove(prefix);
        while (true) {
          final next = independent.firstKeyAfter(prefix);
          if (next == null || !next.startsWith(prefix)) break;
          independent.remove(next);
        }
      }
    }
  }

  final links = <_SourceLink>[];
  final candidates = <_SourceLink>[];
  for (final proxy in proxies) {
    final rawTag = _text(proxy['tag']);
    final tag = rawTag.trim();
    final grouped = proxies.length > 1 || balanced;
    _require(!grouped || tag.isNotEmpty);
    final member = balanced && !independent.containsKey(rawTag);
    (member ? candidates : links).add(
      _sourceLink(
        proxy,
        record: record,
        tag: grouped ? tag : null,
        fullXray: true,
      ),
    );
  }
  final remarks = record['remarks'];
  final title = remarks == null || (remarks is String && remarks.trim().isEmpty)
      ? record['name']
      : remarks;
  return (
    candidates: candidates,
    links: links,
    balancer: balancer,
    autoTitle: safeAutoTitle(title),
  );
}

Iterable<_SourceLink> _recordLinks(_Object raw) sync* {
  if (!raw.keys.any((key) => key.toLowerCase() == 'outbounds')) {
    yield _sourceLink(_fields(raw, _outboundKeys));
    return;
  }
  final record = _recordFields(raw);
  final rawItems = record['outbounds'] as List;
  _require(rawItems.length <= _limit + 2);
  final items = rawItems.map((item) => _fields(item, _outboundKeys)).toList();
  final count = items.takeWhile((item) => item['protocol'] == 'vless').length;
  // Only trailing, unconfigured defaults are inert without routing.
  _require(count > 0 && items.length - count <= 2);
  final tags = <String>{};
  for (final extra in items.skip(count)) {
    final item = _fields(extra, 'tag protocol settings streamSettings mux');
    _require(['freedom', 'blackhole'].contains(item['protocol']));
    // Empty StreamConfig defaults to TCP and empty MuxConfig stays disabled.
    for (final key in ['settings', 'streamSettings', 'mux']) {
      final value = item[key];
      _require(value == null || value is _Object && value.isEmpty);
    }
    if (count > 1) {
      final tag = _text(item['tag']).trim();
      _require(tag.isEmpty || tags.add(tag));
    }
  }
  if (count == 1) {
    yield _sourceLink(items.first, record: record);
    return;
  }
  for (final out in items.take(count)) {
    final tag = _text(out['tag']).trim();
    _require(tag.isNotEmpty && tags.add(tag));
    yield _sourceLink(out, record: record, tag: tag);
  }
}

// The same endpoint can appear as a bare outbound, a one-outbound record,
// or part of a group. Keep the primary URI in all three shapes. Only use
// alternate display fields to disambiguate otherwise identical rows.
_SourceLink _sourceLink(
  _Object out, {
  _Object? record,
  String? tag,
  bool fullXray = false,
}) {
  String title(_Object row) {
    final remarks = _text(row['remarks']).trim();
    return remarks.isEmpty ? _text(row['name']).trim() : remarks;
  }

  final group = record == null ? '' : title(record);
  String displayName(Object? value) => value is String ? value.trim() : '';

  final link = _link(out, record: record, label: tag, fullXray: fullXray);
  // A server address used as a fallback can equal an explicit title.
  final primary = tag == null ? link.name.trim() : group;
  String alternate(Object? value) {
    final text = displayName(value);
    return text == primary || text == tag ? '' : text;
  }

  // Empty slots matter: a missing name is not an alias for the next field.
  // Routing tags are a last resort. A stray internal "proxy" tag alone
  // must not turn a duplicate display name into an extra profile.
  final fallback = tag == null ? alternate(out['tag']) : '';
  final names = [
    alternate(out['remarks']),
    alternate(out['name']),
    alternate(record?['name']),
    if (fallback.isNotEmpty) fallback,
  ];
  return (uri: link.uri, group: primary, tag: tag ?? '', names: names);
}

// Match the native VLESS option bounds. Restrict integers to their JSON
// type and ranges to canonical decimal endpoints before building a URI.
String _positiveInt(Object? value, int max) {
  _require(value is int && value > 0 && value <= max);
  return value.toString();
}

String _range(Object? value, int max) {
  final text = _text(value);
  final match = RegExp(r'^([1-9][0-9]{0,4})-([1-9][0-9]{0,4})$')
      .firstMatch(text);
  _require(match != null);
  final high = int.parse(match![2]!);
  _require(high <= max && int.parse(match[1]!) <= high);
  return text;
}

Map<String, String> _xhttpExtra(_Object raw) {
  final extra = _fields(raw, 'xPaddingBytes xmux');
  final mux = _fields(
    extra['xmux'],
    'hKeepAlivePeriod hMaxReusableSecs maxConnections',
  );
  return {
    'xPaddingBytes': _range(extra['xPaddingBytes'], 4096),
    'xmuxHKeepAlivePeriod': _positiveInt(mux['hKeepAlivePeriod'], 3600),
    'xmuxHMaxReusableSecs': _range(mux['hMaxReusableSecs'], 86400),
    if (mux.containsKey('maxConnections'))
      'xmuxMaxConnections': _positiveInt(mux['maxConnections'], 16),
  };
}

Map<String, String> _grpcOptions(Object? raw, String? sni) {
  final options = _fields(
    raw,
    'authority multiMode serviceName idle_timeout health_check_timeout '
    'permit_without_stream initial_windows_size',
  );
  _require(
    sni != null && options['authority'] == sni && options['multiMode'] == false,
  );
  final service = _text(options['serviceName']);
  _require(
    service.trim().isNotEmpty &&
        !service.runes.any((r) => r >= 0xd800 && r <= 0xdfff) &&
        utf8.encode(service).length <= 255,
  );
  return {
    'serviceName': service,
    if (options.containsKey('idle_timeout'))
      'grpcIdleTimeout': _positiveInt(options['idle_timeout'], 3600),
    if (options.containsKey('health_check_timeout'))
      'grpcHealthCheckTimeout': _positiveInt(
        options['health_check_timeout'],
        3600,
      ),
    if (options.containsKey('permit_without_stream'))
      'grpcPermitWithoutStream': (options['permit_without_stream'] as bool)
          .toString(),
    if (options.containsKey('initial_windows_size'))
      'grpcInitialWindowsSize': _positiveInt(
        options['initial_windows_size'],
        16777216,
      ),
  };
}

({String uri, String name}) _link(
  _Object out, {
  _Object? record,
  String? label,
  required bool fullXray,
}) {
  _require(out['protocol'] == 'vless');
  _require(['', 'asis'].contains(_text(out['targetStrategy']).toLowerCase()));
  if (out['mux'] != null) {
    final mux = _fields(
      out['mux'],
      'enabled concurrency xudpConcurrency xudpProxyUDP443',
    );
    // Xray's MuxConfig.Enabled defaults to false even with concurrency set.
    _require(!mux.containsKey('enabled') || mux['enabled'] == false);
  }
  // Xray also accepts one endpoint and user directly in settings. Keep the
  // two forms exclusive so an address or credential cannot shadow another.
  const userFields = 'id encryption flow email level';
  final settings = _fields(
    out['settings'],
    'vnext address port $userFields packetEncoding',
  );
  final packetEncoding = settings.containsKey('packetEncoding');
  if (packetEncoding) {
    _require(fullXray && settings.remove('packetEncoding') == 'xudp');
  }
  final _Object peer;
  final _Object user;
  if (settings.containsKey('vnext')) {
    _require(settings.length == 1);
    peer = _fields((settings['vnext'] as List).single, 'address port users');
    user = _fields((peer['users'] as List).single, userFields);
  } else {
    peer = settings;
    user = peer;
  }
  final id = _text(user['id']);
  _require(
    RegExp(
      r'^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$',
    ).hasMatch(id),
  );
  _require((user['encryption'] ?? 'none') == 'none');
  final server = _text(peer['address']);
  final port = int.tryParse('${peer["port"]}') ?? 0;
  _require(
    port > 0 &&
        port <= 65535 &&
        server.isNotEmpty &&
        !server.contains(RegExp(r'[\s#@/?%\\]')),
  );
  final stream = _fields(
    out['streamSettings'],
    'network security tlsSettings realitySettings tcpSettings rawSettings xhttpSettings splithttpSettings grpcSettings sockopt',
  );
  final transport = switch (_text(stream['network'] ?? 'tcp').toLowerCase()) {
    'tcp' || 'raw' => 'tcp',
    'xhttp' || 'splithttp' => 'xhttp',
    'grpc' when fullXray => 'grpc',
    _ => throw const FormatException(),
  };
  final tcp = transport == 'tcp';
  final grpc = transport == 'grpc';
  _require(grpc == stream.containsKey('grpcSettings'));
  final security = _text(stream['security']).toLowerCase();
  final reality = security == 'reality';
  _require(reality || security == 'tls');
  final query = <String, String>{
    'type': transport,
    'security': security,
    'encryption': 'none',
    if (packetEncoding) 'packetEncoding': 'xudp',
  };
  if (stream.containsKey('sockopt')) {
    _require(fullXray);
    final socket = _fields(
      stream['sockopt'],
      'tcpKeepAliveIdle tcpKeepAliveInterval',
    );
    for (final key in ['tcpKeepAliveIdle', 'tcpKeepAliveInterval']) {
      query[key] = _positiveInt(socket[key], 3600);
    }
  }
  void add(String key, Object? value) {
    final text = _text(value);
    if (text.isNotEmpty) query[key] = text;
  }

  final flow = _text(user['flow']);
  _require(flow.isEmpty || tcp && flow == 'xtls-rprx-vision');
  add('flow', flow);
  final config = _fields(
    stream['${security}Settings'] ?? <String, dynamic>{},
    reality
        ? 'serverName fingerprint publicKey password shortId show spiderX mldsa65Verify'
        : 'serverName fingerprint alpn allowInsecure disableSystemRoot enableSessionResumption',
  );
  _require(stream[reality ? 'tlsSettings' : 'realitySettings'] == null);
  add('sni', config['serverName']);
  final sni = query['sni'];
  _require(sni == null || Profile.validServerName(sni));
  add('fp', config['fingerprint']);
  if (reality) {
    // Xray only enables additional verification for a non-empty key.
    _require(_text(config['mldsa65Verify']).isEmpty);
    final publicKey = _text(config['publicKey']);
    final password = _text(config['password']);
    final key = password.isEmpty ? publicKey : password;
    _require(publicKey.isEmpty || publicKey == key);
    _require(
      sni != null &&
          RegExp(r'^[A-Za-z0-9_-]{43}$').hasMatch(key) &&
          base64Url.decode(base64Url.normalize(key)).length == 32,
    );
    // REALITYConfig.Build defaults an omitted spiderX to "/".
    _require(['', '/'].contains(_text(config['spiderX'])));
    _require(
      RegExp(r'^(?:[\da-fA-F]{2}){0,8}$').hasMatch(_text(config['shortId'])),
    );
    add('pbk', key);
    add('sid', config['shortId']);
  } else {
    for (final option in [
      'allowInsecure',
      'disableSystemRoot',
      'enableSessionResumption',
    ]) {
      _require((config[option] ?? false) == false);
    }
    // This Xray placeholder requires an inbound MITM context. Treating it as
    // a literal or falling back to the pinned IP changes the TLS identity.
    _require(sni?.toLowerCase() != 'frommitm');
    if (config['alpn'] != null) {
      // Xray's StringList accepts a comma-separated string or an array.
      final alpn = config['alpn'];
      final protocols = alpn is String
          ? alpn.split(',')
          : (alpn as List).cast<String>();
      _require(
        protocols.every(
          (p) =>
              p.isNotEmpty && !p.contains(',') && p.toLowerCase() != 'frommitm',
        ),
      );
      add('alpn', protocols.join(','));
    }
  }
  final specific = stream.entries
      .where(
        (e) =>
            e.key.endsWith('Settings') &&
            e.key != '${security}Settings' &&
            e.value != null,
      )
      .toList();
  if (grpc || specific.isNotEmpty) {
    final value = specific.single;
    if (tcp) {
      _require(['tcpSettings', 'rawSettings'].contains(value.key));
      final tcpOptions = _fields(value.value, 'header acceptProxyProtocol');
      _require((tcpOptions['acceptProxyProtocol'] ?? false) == false);
      if (tcpOptions['header'] != null) {
        // The header loader uses an exact map key, unlike Go structs.
        final header = tcpOptions['header'] as _Object;
        _require(header.length == 1 && header['type'] == 'none');
      }
    } else if (grpc) {
      _require(value.key == 'grpcSettings');
      query.addAll(_grpcOptions(value.value, sni));
    } else {
      _require(['xhttpSettings', 'splithttpSettings'].contains(value.key));
      final options = _fields(
        value.value,
        'mode path host headers extra xPaddingBytes xmux',
      );
      // SplitHTTPConfig.Build retains the outer host, path and mode when
      // extra is present. Never discard provider headers or advanced options.
      final headers = options['headers'] as _Object?;
      _require(headers == null || headers.isEmpty);
      final inline =
          options.containsKey('xPaddingBytes') || options.containsKey('xmux');
      _require(!inline || !options.containsKey('extra'));
      final extra = inline
          ? {'xPaddingBytes': options['xPaddingBytes'], 'xmux': options['xmux']}
          : options['extra'] as _Object?;
      if (extra != null && extra.isNotEmpty) {
        _require(fullXray);
        query.addAll(_xhttpExtra(extra));
      }
      final mode = _text(options['mode']);
      _require(
        ['', 'auto', 'packet-up', 'stream-up', 'stream-one'].contains(mode),
      );
      add('mode', mode);
      for (final key in ['path', 'host']) {
        final text = _text(options[key]);
        // Encoding a lone JSON surrogate would silently substitute U+FFFD.
        _require(!text.runes.any((r) => r >= 0xd800 && r <= 0xdfff));
        if (text.isNotEmpty) query[key] = text;
      }
    }
  }
  final name =
      label ??
      [
            record?['remarks'],
            record?['name'],
            out['remarks'],
            out['name'],
            out['tag'],
          ]
          .map(_text)
          .firstWhere((value) => value.trim().isNotEmpty, orElse: () => server);
  _require(name.length <= 200);
  final uri = Uri(
    scheme: 'vless',
    userInfo: id,
    host: server,
    port: port,
    queryParameters: query,
    // JSON names are literal. Uri preserves existing %XX escapes, so protect
    // '%' without changing the URI (and ID) of other single-profile names.
    fragment: label == null
        ? name.replaceAll('%', '%25')
        : Uri.encodeComponent(name),
  ).toString();
  return (uri: uri, name: name);
}
