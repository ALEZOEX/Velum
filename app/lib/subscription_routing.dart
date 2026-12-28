import 'dart:async';
import 'dart:convert';

import 'package:crypto/crypto.dart' as crypto;

import 'models.dart';
import 'route_dataset.dart';
import 'route_profiles.dart';

/// Compare the ordered effective rules reported by the desktop service.
/// The application never sends a claimed digest. This is a consistency
/// check, independent of the Bearer token and the URI's fingerprint.
String subscriptionRuleDigest(RouteProfile policy, GeoRevision revision) {
  final fields = <String>[
    'velum-rules-v1',
    revision.override ?? '',
    for (final rule in policy.rules) ...[
      rule['action']!,
      rule['type']!,
      rule['value']!,
    ],
  ];
  return crypto.sha256.convert(utf8.encode(jsonEncode(fields))).toString();
}

/// Validate the same restricted vocabulary on disk as at extraction. A policy
/// for one source must never inherit the global list of direct exclusions.
RouteProfile? storedSubscriptionRouting(Object? raw) {
  if (raw == null) return null;
  final profile = RouteProfile.parse(raw, android: true, stored: true);
  final rules = profile.rules;
  const invalid = FormatException('Проверьте правила подписки.');
  if (profile.name != 'Xray' || profile.mode != 'rules' || rules.length < 2) {
    throw invalid;
  }
  for (final (index, row) in rules.indexed) {
    if (index >= rules.length - 2) {
      final expected = index == rules.length - 2 ? 'tcp' : 'udp';
      if (row['type'] != 'protocol' ||
          row['action'] != 'proxy' ||
          row['value'] != expected) {
        throw invalid;
      }
    } else if (!const {
      'domain',
      'domainExact',
      'ip',
      'cidr',
      'geoip',
      'geosite',
    }.contains(row['type'])) {
      throw invalid;
    }
  }
  return immutableSubscriptionRouting(profile);
}

RouteProfile immutableSubscriptionRouting(RouteProfile profile) =>
    profile.copyWith(
      rules: List.unmodifiable(
        profile.rules.map((row) => Map<String, String>.unmodifiable(row)),
      ),
    );

Set<String> subscriptionGeoIds(Subscription source) => {
  for (final profile in [source.approvedRouting, source.suggestedRouting])
    if (profile != null)
      for (final rule in profile.rules)
        if (rule['type'] == 'geosite' || rule['type'] == 'geoip')
          '${rule['type']}:${rule['value']}',
};

/// One queue over the existing authenticated catalog. No network URL,
/// filepath, digest or version is accepted from a subscription. Coalesce
/// identical work and drop stale requests as providers change or disappear.
class SubscriptionGeoQueue {
  SubscriptionGeoQueue({
    required this.current,
    required this.load,
    required this.entries,
    required this.changed,
  });

  final Subscription? Function(String id) current;
  final Future<void> Function({String? install}) load;
  final List<RouteDataset> Function() entries;
  final void Function() changed;

  Future<void> _tail = Future.value();
  final _work = <String, ({Object revision, Future<void> done})>{};
  final _failures = <String, ({Object revision, String error})>{};

  Object _revision(Subscription source) =>
      (source.suggestedRouting, source.approvedRouting);

  bool _valid(String id, Object revision) {
    final source = current(id);
    return source != null && _revision(source) == revision;
  }

  bool busy(String id) {
    final job = _work[id];
    return job != null && _valid(id, job.revision);
  }

  String error(String id) {
    final failure = _failures[id];
    return failure != null && _valid(id, failure.revision) ? failure.error : '';
  }

  Future<void> prepare(Subscription source, {required bool automatic}) {
    final id = source.id;
    final revision = _revision(source);
    if (!_valid(id, revision)) return Future.value();
    final pending = _work[id];
    if (pending?.revision == revision) return pending!.done;
    final ids = subscriptionGeoIds(source);
    if (ids.isEmpty) return Future.value();
    _failures.remove(id);
    // A reconnect or catalog reset may enqueue the very same revision again.
    // A completion belonging to the old queue must not retire that new job.
    late final Future<void> done;
    done = _tail.then((_) async {
      bool ownsJob() => identical(_work[id]?.done, done);
      bool stale() => !ownsJob() || !_valid(id, revision);
      try {
        if (stale()) return;
        await load();
        if (stale()) return;
        final pinned = {
          for (final entry in entries())
            if (ids.contains(entry.id)) entry.id: entry,
        };
        // A feed may request missing data, but cannot update an already
        // trusted revision used by other profiles. The user's scheduled
        // update preference and explicit catalog actions are independent.
        bool shouldInstall(RouteDataset entry) =>
            entry.canInstall && !entry.installed;
        final needed = pinned.values.where(shouldInstall);
        // A provider cannot turn automatic discovery into unbounded downloads.
        // Users may explicitly request larger sets through the same review.
        void checkLimit(int count, int bytes) {
          if (automatic && (count > 8 || bytes > 8 * 1024 * 1024)) {
            throw const FormatException(
              'Для большого набора подтвердите загрузку.',
            );
          }
        }

        checkLimit(needed.length, needed.fold<int>(0, (n, e) => n + e.size));
        var attempts = 0;
        var bytes = 0;
        var failed = false;
        for (final id in ids) {
          if (stale()) return;
          final expected = pinned[id];
          final actual = entries().where((e) => e.id == id).firstOrNull;
          if (expected == null ||
              actual == null ||
              expected.sha256 != actual.sha256 ||
              expected.version != actual.version) {
            failed = true;
            continue;
          }
          if (shouldInstall(actual)) {
            // Each install refreshes the inventory. A previously valid file
            // may now be missing. Count failed attempts against both limits.
            attempts++;
            bytes += actual.size;
            checkLimit(attempts, bytes);
            try {
              await load(install: id);
            } on FormatException {
              failed = true;
            }
          }
        }
        if (stale()) return;
        final missing = ids.difference({
          for (final e in entries())
            if (e.installed) e.id,
        });
        if (ids.length != pinned.length) {
          throw const FormatException(
            'Часть геобаз отсутствует в доверенном каталоге Velum.',
          );
        }
        if (missing.isNotEmpty || failed) {
          throw const FormatException(
            'Не все геобазы удалось скачать и проверить.',
          );
        }
      } catch (e) {
        if (!stale()) {
          _failures[id] = (
            revision: revision,
            error: e is FormatException
                ? e.message
                : 'Не удалось подготовить геобазы.',
          );
        }
      } finally {
        if (ownsJob()) {
          _work.remove(id);
          changed();
        }
      }
    });
    _tail = done;
    _work[id] = (revision: revision, done: done);
    changed();
    return done;
  }

  void clear() {
    _work.clear();
    _failures.clear();
  }

  void prune() {
    _work.removeWhere((id, job) => !_valid(id, job.revision));
    _failures.removeWhere((id, failure) => !_valid(id, failure.revision));
  }
}
