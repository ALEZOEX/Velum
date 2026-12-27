import 'dart:convert';

import 'package:flutter/foundation.dart';

import 'imports.dart';
import 'models.dart';
import 'profile_file.dart';

/// Null means that only the HTTPS subscription source is known.
SubscriptionImport? _parseDraft(String input) {
  if (input.length > maxImportBytes ||
      utf8.encode(input).length > maxImportBytes) {
    throw const FormatException('Данные больше 1 МБ.');
  }
  final payload = unwrapImport(input);
  if (subscriptionSource(payload) != null) return null;
  return parseSubscription(payload);
}

// Hashing every profile in a long list can block typing and scrolling.
SubscriptionImport? _parseFileDraft(String input) {
  if (!isLocalJson(input)) return _parseDraft(input);
  // Keep the existing ordinary JSON and SIP008 path. A full Xray document
  // needs a different, explicit confirmation before saving just its servers.
  if (input.length <= maxImportBytes &&
      utf8.encode(input).length <= maxImportBytes) {
    try {
      return parseSubscription(input);
    } on FormatException {
      // The full decoder still validates all rows, keys and transport options.
    }
  }
  return XrayServerFile.parse(input);
}

Future<SubscriptionImport?> parseImportDraft(
  String input, {
  bool fromFile = false,
}) async {
  final parse = fromFile ? _parseFileDraft : _parseDraft;
  if (input.length > 16384) return compute(parse, input);
  return parse(input);
}

/// Never interpolate supplied names, endpoints, arbitrary query values or
/// parser errors in the preview. Only display counters and fixed labels.
class ImportPreview {
  const ImportPreview(
    this.title,
    this.detail, {
    this.warning,
    this.remote = false,
  });

  final String title;
  final String detail;
  final String? warning;
  final bool remote;

  static const subscription = ImportPreview(
    'HTTPS-подписка',
    'Пока известна только ссылка. Список серверов загрузится после подтверждения.',
    remote: true,
  );

  static const invalid = ImportPreview(
    'Не удалось распознать данные',
    'Проверьте ссылку или формат списка.',
  );

  factory ImportPreview.local(SubscriptionImport parsed, List<Profile> saved) {
    final existing = saved
        .where((p) => p.subscriptionId == null && !p.wireGuard)
        .map(parsed.identity)
        .toSet();
    final protocols = <String, int>{};
    final transports = <String, int>{};
    var added = 0;
    for (final profile in parsed.profiles) {
      if (existing.contains(parsed.identity(profile))) continue;
      added++;
      final protocol = profile.protocol;
      final transport = _transport(profile);
      protocols[protocol] = (protocols[protocol] ?? 0) + 1;
      transports[transport] = (transports[transport] ?? 0) + 1;
    }
    final duplicates = parsed.received - added;
    String counts(Map<String, int> items) =>
        items.entries.map((e) => '${e.key} ${e.value}').join(' · ');
    final warnings = [
      if (parsed is XrayServerFile) 'Будут добавлены только серверы. Правила, DNS и автоподбор из файла не применятся.',
      if (duplicates > 0) 'Пропустим дубликаты ($duplicates).',
      if (saved.length + added > maxProfiles)
        'Не хватает места. Лимит — $maxProfiles профилей.',
    ];
    return ImportPreview(
      '${parsed.format.label} · новых профилей — $added из ${parsed.received}',
      added == 0 ? '' : '${counts(protocols)}\n${counts(transports)}',
      warning: warnings.isEmpty ? null : warnings.join(' '),
    );
  }
}

String _transport(Profile profile) {
  final uri = Uri.parse(profile.uri);
  if (uri.scheme == 'hy2' || uri.scheme == 'hysteria2') return 'UDP';
  final kind = isVmessJson(uri)
      ? decodeVmessJson(profile.uri)['net']
      : uri.queryParameters['type'];
  return switch (kind) {
    null || '' || 'tcp' || 'raw' => 'TCP',
    'xhttp' || 'splithttp' => 'XHTTP',
    'ws' => 'WS',
    'grpc' => 'gRPC',
    'httpupgrade' => 'HTTPUpgrade',
    'http' || 'h2' => 'HTTP/2',
    _ => 'Прочие',
  };
}
