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

/// Metadata reported by the authenticated service. An installation request
/// carries exactly one advertised ID. URLs and hashes never come from the UI.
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
