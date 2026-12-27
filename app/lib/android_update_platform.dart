import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';

import 'android_release.dart';

enum UpdateMode { manual, notify, unmetered }

class AndroidBuild {
  const AndroidBuild({
    required this.version,
    required this.abi,
    required this.directory,
    required this.mode,
    required this.checkedAt,
    required this.canInstall,
    this.suppressed,
    this.available,
  });

  final String version;
  final String abi;
  final Directory directory;
  final UpdateMode mode;
  final int checkedAt;
  final bool canInstall;
  final String? suppressed;
  final AndroidRelease? available;
}

/// The Android side owns the install directory, signer and permission checks.
/// None of this state belongs in a subscription or a portable profile backup.
class AndroidUpdatePlatform {
  static const _channel = MethodChannel('app.velum/update');

  Future<AndroidBuild?> info() async {
    final data = await _channel.invokeMapMethod<String, dynamic>('info');
    if (data == null || data['supported'] != true) return null;
    final directory = Directory(data['directory'] as String);
    if (!directory.isAbsolute ||
        !directory.path.endsWith('/velum-updates') ||
        !const ['arm64-v8a', 'x86_64'].contains(data['abi'])) {
      throw const FormatException();
    }
    AndroidRelease? available;
    final offer = data['available'];
    if (offer is String && offer.isNotEmpty && offer.length <= 512) {
      try {
        available = AndroidRelease.cached(
          jsonDecode(offer),
          data['version'] as String,
          data['abi'] as String,
        );
      } on FormatException {
        // Ignore invalid cached metadata. Installation always verifies the APK.
      }
    }
    return AndroidBuild(
      available: available,
      suppressed: data['suppressed'] as String?,
      version: data['version'] as String,
      abi: data['abi'] as String,
      directory: directory,
      mode:
          UpdateMode.values.where((m) => m.name == data['mode']).firstOrNull ??
          UpdateMode.manual,
      checkedAt: data['checkedAt'] as int,
      canInstall: data['canInstall'] == true,
    );
  }

  Future<void> mode(UpdateMode value) => _accept('mode', value.name);

  Future<void> markChecked(AndroidRelease? value) =>
      _accept('checked', value == null ? '' : jsonEncode(value.metadata));

  Future<void> suppress(String version) => _accept('suppress', version);

  Future<bool> unmetered() async =>
      await _channel.invokeMethod<bool>('unmetered') == true;

  Future<void> verify(AndroidRelease release) =>
      _accept('verify', release.metadata);

  Future<void> permission() => _accept('permission');

  Future<void> install(AndroidRelease release) =>
      _accept('install', release.metadata);

  Future<void> _accept(String method, [Object? data]) async {
    if (await _channel.invokeMethod<bool>(method, data) != true) {
      throw const FormatException();
    }
  }
}

/// One private, disposable slot. A torn pair is never an install candidate.
/// The APK is verified natively again before writing a PackageInstaller session.
class UpdateCache {
  UpdateCache(this.build);
  final AndroidBuild build;

  File _file(String name) => File.fromUri(build.directory.uri.resolve(name));
  Future<bool> _exists(File file) async {
    if (await FileSystemEntity.type(build.directory.path, followLinks: false) !=
        FileSystemEntityType.directory) {
      throw const FormatException();
    }
    final type = await FileSystemEntity.type(file.path, followLinks: false);
    if (type == FileSystemEntityType.notFound) return false;
    if (type != FileSystemEntityType.file) throw const FormatException();
    return true;
  }

  Future<void> _remove(String name) async {
    final file = _file(name);
    if (await _exists(file)) await file.delete();
  }

  Future<void> discard() async {
    for (final name in [
      'candidate.json',
      'candidate.apk',
      'candidate.part',
      'candidate.tmp',
    ]) {
      await _remove(name);
    }
  }

  Future<AndroidRelease?> read() async {
    // No downloads can run concurrently with this check.
    await _remove('candidate.part');
    await _remove('candidate.tmp');
    final json = _file('candidate.json');
    final apk = _file('candidate.apk');
    if (!await _exists(json)) {
      if (await _exists(apk)) await apk.delete();
      return null;
    }
    if (!await _exists(apk) || await json.length() > 512) {
      throw const FormatException();
    }
    final data = jsonDecode(await json.readAsString());
    // An app replacement keeps its cache. A consumed download is no error.
    if (data is Map && data['version'] == build.version) {
      await discard();
      return null;
    }
    final release = AndroidRelease.cached(data, build.version, build.abi);
    if (release == null || await apk.length() != release.size) {
      throw const FormatException();
    }
    return release;
  }

  Future<void> publish(AndroidRelease release) async {
    final temp = _file('candidate.tmp');
    final json = _file('candidate.json');
    if (await _exists(json) || await _exists(temp)) {
      throw const FormatException();
    }
    await temp.create(exclusive: true);
    await temp.writeAsString(jsonEncode(release.metadata), flush: true);
    await temp.rename(json.path);
  }
}
