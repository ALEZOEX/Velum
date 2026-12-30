import 'dart:convert';

const androidReleasePageSize = 100;

class AndroidRelease {
  const AndroidRelease({
    required this.version,
    required this.abi,
    required this.size,
    required this.sha256,
    required this.url,
  });

  final String version;
  final String abi;
  final int size;
  final String sha256;
  final Uri url;

  // Persist the selected identity only, never the temporary CDN link.
  Map<String, Object> get metadata => {
    'version': version,
    'abi': abi,
    'size': size,
    'sha256': sha256,
  };

  bool newerThan(AndroidRelease older) =>
      _Version.parse(version)!.compareTo(_Version.parse(older.version)!) > 0;

  static AndroidRelease? cached(Object? data, String installed, String abi) {
    if (data is! Map ||
        data.length != 4 ||
        data['abi'] != abi ||
        data['version'] is! String ||
        !_abis.contains(abi)) {
      return null;
    }
    final version = _Version.parse(data['version'] as String);
    final current = _Version.parse(installed);
    if (version == null || current == null || !current.accepts(version)) {
      return null;
    }
    return _candidate(version, abi, data['size'], data['sha256']);
  }
}

const _base = 'https://github.com/ALEZOEX/Velum/releases/download/';
const _abis = {'arm64-v8a', 'x86_64'};
const _number = r'(0|[1-9][0-9]{0,8})';
final _pattern = RegExp(
  '^$_number\\.$_number\\.$_number(?:-(alpha|beta)\\.$_number'
  '(?:-preview\\.$_number)?)?\$',
);

class _Version implements Comparable<_Version> {
  const _Version(this.text, this.parts, this.preview);

  final String text;
  final List<int> parts;
  final bool preview;

  static _Version? parse(String text) {
    final match = _pattern.firstMatch(text);
    if (match == null) return null;
    return _Version(text, [
      for (var i = 1; i <= 3; i++) int.parse(match[i]!),
      switch (match[4]) {
        'alpha' => 0,
        'beta' => 1,
        _ => 2,
      },
      int.parse(match[5] ?? '0'),
      // Full releases follow every permitted (at most nine digit) preview.
      match[6] == null ? 1000000000 : int.parse(match[6]!),
    ], match[6] != null);
  }

  bool get stable => parts[3] == 2;

  bool accepts(_Version target) =>
      (preview || !target.preview) &&
      (!stable || target.stable) &&
      target.compareTo(this) > 0;

  String get tag => preview ? 'android-v$text' : 'v$text';

  static _Version? fromTag(String tag) {
    final prefix = tag.startsWith('android-v') ? 'android-v' : 'v';
    if (!tag.startsWith(prefix)) return null;
    final parsed = parse(tag.substring(prefix.length));
    return parsed?.tag == tag ? parsed : null;
  }

  @override
  int compareTo(_Version other) {
    for (var i = 0; i < parts.length; i++) {
      final order = parts[i].compareTo(other.parts[i]);
      if (order != 0) return order;
    }
    return 0;
  }

  // Split APKs use velum-android-<abi>-alpha.N.apk (likewise beta.N).
  // For future stable tags require the full X.Y.Z suffix.
  String filename(String abi) {
    final suffix = stable ? text : text.substring(text.indexOf('-') + 1);
    return 'velum-android-$abi-$suffix.apk';
  }

  String download(String abi) => '$_base$tag/${filename(abi)}';
}

bool isValidAndroidUpdateUrl(Uri url) {
  final segments = url.pathSegments;
  if (segments.length != 6) return false;
  final version = _Version.fromTag(segments[4]);
  if (version == null) return false;
  return _abis.any((abi) => url.toString() == version.download(abi));
}

/// An eligible Android release exists but no usable split can be verified.
class IncompleteAndroidRelease implements Exception {
  const IncompleteAndroidRelease();
}

/// A full catalog can displace an entire release channel.
class AndroidReleasePageFull implements Exception {
  const AndroidReleasePageFull();
}

/// Stable installations follow stable releases. Alpha and beta installations
/// also accept later prereleases. Only preview installs follow Android previews.
AndroidRelease? newestAndroidRelease(
  String body, {
  required String installedVersion,
  required String abi,
  bool strict = false,
}) {
  final installed = _Version.parse(installedVersion);
  if (installed == null || !_abis.contains(abi)) return null;
  final Object? releases;
  try {
    releases = jsonDecode(body);
  } on FormatException {
    if (strict) rethrow;
    return null;
  }
  if (releases is! List) {
    if (strict) throw const FormatException();
    return null;
  }
  if (strict &&
      releases.any((item) => item is! Map || item['tag_name'] is! String)) {
    throw const FormatException();
  }

  final counts = <String, int>{};
  for (final item in releases) {
    if (item is Map && item['tag_name'] is String) {
      counts.update(item['tag_name'], (n) => n + 1, ifAbsent: () => 1);
    }
  }
  var best = installed;
  var incomplete = false;
  var includesCurrent = false;
  AndroidRelease? result;
  for (final item in releases) {
    if (item is! Map || item['draft'] != false) continue;
    final tag = item['tag_name'];
    if (tag is! String) continue;
    final version = _Version.fromTag(tag);
    if (version == null || item['prerelease'] != !version.stable) continue;
    final assets = item['assets'];
    if (version.text == installed.text) {
      includesCurrent = counts[tag] == 1 && _apk(assets, version, abi) != null;
      continue;
    }
    if (!installed.accepts(version) || version.compareTo(best) <= 0) continue;
    final apk = counts[tag] == 1 ? _apk(assets, version, abi) : null;
    if (apk != null) {
      best = version;
      result = apk;
    } else if (strict &&
        (version.preview || _includesAndroid(assets, version))) {
      // A regular desktop release can legitimately ship without any APK.
      incomplete = true;
    }
  }
  if (result == null && incomplete) throw const IncompleteAndroidRelease();
  // Once there are 100 releases, even a current install gets a full page.
  // Distinguish that case from a channel missing from our window.
  if (strict &&
      result == null &&
      !includesCurrent &&
      releases.length >= androidReleasePageSize) {
    throw const AndroidReleasePageFull();
  }
  return result;
}

bool _includesAndroid(Object? assets, _Version version) =>
    assets is List &&
    assets.any(
      (asset) =>
          asset is Map &&
          _abis.any(
            (abi) =>
                asset['name'] == version.filename(abi) ||
                asset['browser_download_url'] == version.download(abi),
          ),
    );

AndroidRelease? _apk(Object? assets, _Version version, String abi) {
  if (assets is! List) return null;
  final name = version.filename(abi);
  final url = version.download(abi);
  Map? match;
  for (final asset in assets) {
    if (asset is! Map) continue;
    if (asset['name'] != name && asset['browser_download_url'] != url) continue;
    if (match != null) return null;
    match = asset;
  }
  if (match == null ||
      match['name'] != name ||
      match['browser_download_url'] != url ||
      match['state'] != 'uploaded') {
    return null;
  }
  final digest = match['digest'];
  if (digest is! String || !digest.startsWith('sha256:')) return null;
  return _candidate(version, abi, match['size'], digest.substring(7));
}

AndroidRelease? _candidate(
  _Version version,
  String abi,
  Object? size,
  Object? digest,
) {
  if (size is! int ||
      size <= 0 ||
      size > 160 * 1024 * 1024 ||
      digest is! String ||
      !RegExp(r'^[0-9a-fA-F]{64}$').hasMatch(digest)) {
    return null;
  }
  return AndroidRelease(
    version: version.text,
    abi: abi,
    size: size,
    sha256: digest.toLowerCase(),
    url: Uri.parse(version.download(abi)),
  );
}
