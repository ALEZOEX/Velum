import 'dart:async';

import 'package:flutter/foundation.dart';

import 'android_release.dart';
import 'android_update_http.dart';
import 'android_update_platform.dart';

enum UpdateStep {
  idle,
  opening,
  checking,
  saving,
  downloading,
  verifying,
  installing,
}

/// One foreground owner per Android engine. Refreshing VPN stats cannot
/// trigger an update, and only explicit commands can enter the installer.
class AndroidUpdates extends ChangeNotifier {
  AndroidUpdates({
    AndroidUpdatePlatform? platform,
    AndroidUpdateHttp? http,
    DateTime Function()? clock,
    this.onOffer,
  }) : _platform = platform ?? AndroidUpdatePlatform(),
       _http = http ?? AndroidUpdateHttp(),
       _clock = clock ?? DateTime.now;

  final AndroidUpdatePlatform _platform;
  final AndroidUpdateHttp _http;
  final DateTime Function() _clock;
  final VoidCallback? onOffer;
  bool _closed = false;
  bool _foreground = true;
  bool _cancelled = false;
  String? _offered;
  AndroidBuild? build;
  AndroidRelease? release;
  UpdateMode mode = UpdateMode.manual;
  UpdateStep step = UpdateStep.idle;
  int received = 0;
  bool ready = false;
  bool unavailable = false;
  String? error;
  String? note;

  bool get busy => step != UpdateStep.idle;
  bool get cancellable =>
      step == UpdateStep.checking || step == UpdateStep.downloading;

  void _emit() {
    if (!_closed) notifyListeners();
  }

  void _step(UpdateStep next) {
    step = next;
    _emit();
  }

  Future<void> _execute(
    UpdateStep initial,
    Future<void> Function() task,
    String failure,
  ) async {
    if (_closed || busy) return;
    error = null;
    note = null;
    _cancelled = false;
    _suppressTransfer = false;
    _step(initial);
    try {
      await task();
    } catch (_) {
      if (!_cancelled) error ??= failure;
    } finally {
      if (_cancelled) {
        note = step == UpdateStep.checking
            ? 'Проверка отменена'
            : 'Загрузка отменена';
      }
      _step(UpdateStep.idle);
    }
  }

  void pause() {
    _foreground = false;
    if (cancellable) {
      _cancelled = true;
      _http.cancel();
    }
  }

  void cancel() {
    if (!cancellable) return;
    _suppressTransfer = step == UpdateStep.downloading;
    _cancelled = true;
    _http.cancel();
  }

  @override
  void dispose() {
    _closed = true;
    _http.cancel();
    super.dispose();
  }

  bool get _stop => _closed || _cancelled || !_foreground;

  // A verified, previously downloaded package is usable offline. Checks can
  // still discover a newer release without silently deleting the saved APK.
  AndroidRelease? newer;
  String? _suppressed;
  bool _suppressTransfer = false;
  bool _openingPage = false;
  DateTime? _retryAt;

  bool get _throttled => _retryAt?.isAfter(_clock()) == true;

  void _backoff() {
    _retryAt = _clock().add(const Duration(minutes: 15));
  }

  void _choose(AndroidRelease? next) {
    if (ready) {
      newer = next != null && next.newerThan(release!) ? next : null;
    } else {
      release = next;
      newer = null;
    }
  }

  /// A manual policy never contacts GitHub merely because the user opened
  /// settings. A second page open while loading the policy joins that load.
  Future<void> resume({bool openPage = false}) async {
    if (_closed) return;
    if (!openPage) _foreground = true;
    if (!_foreground) return;
    if (busy) {
      if (openPage && step == UpdateStep.opening) _openingPage = true;
      return;
    }
    _openingPage = openPage;
    var offer = false;
    await _execute(UpdateStep.opening, () async {
      final installed = build = await _platform.info();
      unavailable = installed == null;
      if (installed == null || _stop) return;
      mode = installed.mode;
      _suppressed = installed.suppressed;
      final automatic = !_openingPage && mode != UpdateMode.manual;
      if (!automatic && !_openingPage && !ready) return;
      final cache = UpdateCache(installed);
      try {
        final saved = await cache.read();
        if (saved != null) {
          _step(UpdateStep.verifying);
          await _platform.verify(saved);
          release = saved;
        }
        ready = saved != null;
      } catch (_) {
        ready = false;
        error = 'Файл обновления не прошёл проверку';
        await cache.discard();
        return;
      }
      _choose(installed.available);
      if (!automatic || _stop) return;
      final age = _clock().millisecondsSinceEpoch - installed.checkedAt;
      if (!_throttled &&
          (installed.checkedAt == 0 ||
              age < 0 ||
              age >= const Duration(days: 1).inMilliseconds)) {
        await _check(installed);
      }
      if (release == null || _stop) return;
      offer = ready || release!.version != _suppressed;
      if (offer &&
          !ready &&
          !_throttled &&
          mode == UpdateMode.unmetered &&
          await _platform.unmetered() &&
          !_stop) {
        await _download(automatic: true);
      }
    }, 'Не удалось проверить обновления Velum');
    final version = (newer ?? release)?.version;
    if (offer && !_stop && version != null && version != _offered) {
      _offered = version;
      onOffer?.call();
    }
  }

  Future<void> changeMode(UpdateMode next) async {
    if (next == mode || build == null) return;
    await _execute(UpdateStep.opening, () async {
      await _platform.mode(next);
      mode = next;
    }, 'Не удалось сохранить режим обновления');
    if (error == null && !_stop && next != UpdateMode.manual && !ready) {
      await resume();
    }
  }

  Future<void> check() async {
    final installed = build;
    if (installed == null || !_foreground) return;
    await _execute(
      UpdateStep.checking,
      () => _check(installed),
      'Не удалось получить список выпусков с GitHub',
    );
  }

  Future<void> _check(AndroidBuild installed) async {
    _step(UpdateStep.checking);
    if (_stop) return;
    try {
      final body = await _http.releases();
      if (_stop) return;
      final next = newestAndroidRelease(
        body,
        installedVersion: installed.version,
        abi: installed.abi,
        strict: true,
      );
      _step(UpdateStep.saving);
      await _platform.markChecked(next);
      if (_closed) return;
      _retryAt = null;
      _choose(next);
      if (next == null || (ready && newer == null)) {
        note = 'В проверенном списке нет более нового подходящего APK';
      }
    } catch (e) {
      if (!_cancelled) {
        _backoff();
        if (e is AndroidReleasePageFull) {
          error =
              'В последних $androidReleasePageSize выпусках нет APK вашей или более новой версии. '
              'Проверьте список выпусков Velum на GitHub.';
        } else if (e is IncompleteAndroidRelease) {
          error =
              'В выпуске нет проверенного APK для этого устройства. '
              'Повторите проверку позже.';
        }
      }
      rethrow;
    }
  }

  Future<void> download() async {
    if (build == null ||
        release == null ||
        (ready && newer == null) ||
        !_foreground) {
      return;
    }
    await _execute(
      UpdateStep.downloading,
      () => _download(automatic: false),
      'Не удалось скачать и проверить APK',
    );
  }

  Future<void> _download({required bool automatic}) async {
    final selected = newer ?? release!;
    final cache = UpdateCache(build!);
    ready = false;
    release = selected;
    newer = null;
    received = 0;
    _step(UpdateStep.downloading);
    try {
      await cache.discard();
      if (_stop) return;
      await _http.download(
        url: selected.url,
        size: selected.size,
        sha256: selected.sha256,
        directory: build!.directory,
        canContinue: () async =>
            !_stop && (!automatic || await _platform.unmetered()),
        onProgress: (bytes) {
          if (_stop) return;
          received = bytes;
          _emit();
        },
      );
      if (_stop) return;
      _step(UpdateStep.verifying);
      await _platform.verify(selected);
      if (_closed) return;
      await cache.publish(selected);
      ready = true;
      _retryAt = null;
      note = null;
    } catch (_) {
      if (!_cancelled) {
        _backoff();
        error = step == UpdateStep.verifying
            ? 'Файл обновления не прошёл проверку'
            : 'Загрузка прервана. Попробуйте ещё раз.';
      }
    } finally {
      if (!ready) await cache.discard();
      if (_suppressTransfer && !_closed) {
        await _platform.suppress(selected.version);
        _suppressed = selected.version;
      }
    }
  }

  Future<void> discard() async {
    final installed = build;
    if (installed == null || !ready) return;
    await _execute(UpdateStep.opening, () async {
      await _platform.suppress(release!.version);
      _suppressed = release!.version;
      ready = false;
      await UpdateCache(installed).discard();
      release = newer ?? release;
      newer = null;
      note = 'Скачанный APK удалён';
    }, 'Не удалось удалить скачанный APK');
  }

  Future<void> permission() async {
    if (!ready || build?.canInstall != false || !_foreground) return;
    await _execute(
      UpdateStep.opening,
      _platform.permission,
      'Откройте разрешение на установку приложений в настройках Android',
    );
  }

  Future<void> install({required bool Function() disconnected}) async {
    final selected = release;
    if (selected == null ||
        !ready ||
        !disconnected() ||
        build?.canInstall != true ||
        !_foreground) {
      return;
    }
    await _execute(UpdateStep.installing, () async {
      // The service rechecks session state, and revalidates the bytes and
      // signer immediately before passing them to the Android installer.
      if (_stop || !disconnected()) return;
      await _platform.install(selected);
      note = 'Подтвердите установку в Android';
    }, 'Не удалось передать обновление в Android. Проверьте APK и разрешение.');
  }
}
