import 'route_rules.dart';

enum DatasetIssue {
  integrity('Набор не прошёл проверку контрольной суммы или размера.'),
  invalid(
    'Версия или формат набора не поддерживается. Проверьте обновления Velum.',
  ),
  cache(
    'Служба не смогла безопасно открыть файл. Проверьте права на каталог геобаз.',
  );

  const DatasetIssue(this.message);
  final String message;
}

// Only revisions bundled with Velum may be selected. The standard revision
// has no wire or storage override, including after switching back.
enum GeoRevision {
  standard('45a96d80ce08dff8da0a4b8e3832ca5c6ebf0088', 'Стандартная'),
  updated('3136ff1071dc3189e43f31912dce6e48b63610ad', 'Обновлённая');

  const GeoRevision(this.version, this.name);
  final String version, name;
  String get label => '$name · ${version.substring(0, 8)}';
  String? get override => this == standard ? null : version;
  GeoRevision get alternative => this == standard ? updated : standard;

  static GeoRevision read(Map<String, dynamic> settings) {
    if (!settings.containsKey('geoRevision')) return standard;
    return values.firstWhere(
      (e) => settings['geoRevision'] == e.version,
      orElse: () => throw const FormatException('Неизвестная версия геобаз.'),
    );
  }
}

/// Metadata reported by the authenticated service. An installation request
/// carries a pinned revision and ID. URLs and hashes never come from the UI.
class RouteDataset {
  const RouteDataset._(
    this.id,
    this.size,
    this.count,
    this.sha256,
    this.version,
    this.installed,
    this.installedVersion,
    this.installedSha256,
    this.updateAvailable,
    this.issue,
  );
  final String id, sha256, version;
  final int size, count;
  final bool installed, updateAvailable;
  final DatasetIssue? issue;
  bool get canInstall =>
      (!installed || updateAvailable) &&
      (issue == null || issue == DatasetIssue.integrity);
  final String? installedVersion, installedSha256;
  String get type => id.split(':').first;
  String get name => id.split(':').last;
  String get title => '${routeTypes[type]} · $name';

  static List<RouteDataset> parse(Map<String, dynamic> response) {
    const invalid = FormatException('Некорректный каталог геобаз.');
    final rows = response['entries'];
    if (rows is! List) throw invalid;
    final ids = <String>{};
    final result = <RouteDataset>[];
    for (final row in rows) {
      if (row is! Map) throw invalid;
      final id = row['id'],
          size = row['size'],
          count = row['count'],
          sha = row['sha256'],
          version = row['version'],
          installed = row['installed'];
      if (id is! String ||
          !RegExp(r'^(geoip|geosite):[a-z][a-z0-9_-]{0,31}$').hasMatch(id) ||
          !ids.add(id) ||
          size is! int ||
          size < 1 ||
          size > 2 * 1024 * 1024 ||
          count is! int ||
          count < 1 ||
          count > 65536 ||
          sha is! String ||
          !RegExp(r'^[a-fA-F0-9]{64}$').hasMatch(sha) ||
          version is! String ||
          !RegExp(r'^[a-fA-F0-9]{40}$').hasMatch(version) ||
          installed is! bool) {
        throw invalid;
      }
      final update = row['updateAvailable'] ?? false;
      final previous = row['installedVersion'];
      final digest = row['installedSha256'];
      final code = row['localError'];
      final issue = code == null
          ? null
          : DatasetIssue.values.where((e) => e.name == code).firstOrNull;
      if (code != null &&
          (issue == null || installed || previous != null || digest != null)) {
        throw invalid;
      }
      if (update is! bool ||
          previous != null &&
              (previous is! String ||
                  !RegExp(r'^[a-fA-F0-9]{40}$').hasMatch(previous)) ||
          digest != null &&
              (digest is! String ||
                  !RegExp(r'^[a-fA-F0-9]{64}$').hasMatch(digest)) ||
          update &&
              (!installed ||
                  previous == null ||
                  digest == null ||
                  previous == version)) {
        throw invalid;
      }
      // Legacy inventories may omit both installed fields. When present
      // they must agree with the pin unless reporting an explicit fallback.
      if (!update &&
          (previous != null || digest != null) &&
          (!installed || previous != version || digest != sha)) {
        throw invalid;
      }
      result.add(
        RouteDataset._(
          id,
          size,
          count,
          sha,
          version,
          installed,
          previous as String?,
          digest as String?,
          update,
          issue,
        ),
      );
    }
    return List.unmodifiable(result);
  }
}

bool usesDatasets(Object? rows) =>
    rows is List &&
    rows.any(
      (row) =>
          row is Map && (row['type'] == 'geoip' || row['type'] == 'geosite'),
    );

/// Match every row, even when two revisions share identical file bytes.
/// A legacy daemon can accept a query string while ignoring the revision.
void verifyGeoInventory(
  List<RouteDataset> entries,
  GeoRevision revision, {
  List<RouteDataset>? previous,
  bool sameInstalled = false,
}) {
  const invalid = FormatException(
    'Служба не подтвердила версию геобаз. Обновите службу и список наборов.',
  );
  if (entries.isEmpty ||
      (previous != null && previous.length != entries.length)) {
    throw invalid;
  }
  final before = {
    for (final row in previous ?? const <RouteDataset>[]) row.id: row,
  };
  for (final entry in entries) {
    if (entry.version != revision.version ||
        entry.updateAvailable ||
        entry.installed &&
            (entry.installedVersion != entry.version ||
                entry.installedSha256 != entry.sha256)) {
      throw invalid;
    }
    if (previous == null) continue;
    final old = before[entry.id];
    if (old == null ||
        old.sha256 != entry.sha256 ||
        old.size != entry.size ||
        old.count != entry.count ||
        sameInstalled && old.issue != entry.issue ||
        (old.installed || sameInstalled) && old.installed != entry.installed) {
      throw invalid;
    }
  }
}

/// Snapshot used for both preparation and the final pre-commit rescan.
class GeoRevisionPlan {
  GeoRevisionPlan(this.source, this.target, this.entries, this.candidate) {
    verifyGeoInventory(entries, source);
    verifyGeoInventory(candidate, target);
    if (entries.any((row) => row.issue != null)) {
      throw const FormatException(
        'Исправьте ошибки установленных наборов перед сменой версии.',
      );
    }
    final ids = entries.map((row) => row.id).toSet();
    if (ids.length != candidate.length ||
        !candidate.every((e) => ids.contains(e.id))) {
      throw const FormatException(
        'Состав каталога изменился. Обновите список.',
      );
    }
  }

  final GeoRevision source, target;
  final List<RouteDataset> entries, candidate;

  late final requiredIds = Set<String>.unmodifiable({
    for (final entry in entries)
      if (entry.installed) entry.id,
  });

  void verifyReady(List<RouteDataset> current, List<RouteDataset> ready) {
    verifyGeoInventory(current, source, previous: entries, sameInstalled: true);
    verifyGeoInventory(ready, target, previous: candidate);
    if (!ready
        .where((row) => row.installed)
        .map((e) => e.id)
        .toSet()
        .containsAll(requiredIds)) {
      throw const FormatException('Не все наборы новой версии установлены.');
    }
  }
}
