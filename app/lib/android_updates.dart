import 'dart:async';

import 'package:flutter/foundation.dart';

import 'android_release.dart';
import 'android_update_http.dart';
import 'android_update_platform.dart';

enum UpdateStep { idle, opening, checking, downloading, verifying, installing }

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
    _step(initial);
    try {
      await task();
    } catch (_) {
      if (!_cancelled) error ??= failure;
    } finally {
      if (_cancelled) note = 'Загрузка отменена';
      _step(UpdateStep.idle);
    }
  }

  void pause() {
    _foreground = false;
    cancel();
  }

  void cancel() {
    if (!cancellable) return;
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

  /// Restoring a locally verified APK works offline. A manual policy never
  /// contacts GitHub merely because the user opened the settings page.
  Future<void> resume({bool openPage = false}) async {
    _foreground = true;
    if (busy || _closed) return;
    var offer = false;
    await _execute(UpdateStep.opening, () async {
      final installed = build = await _platform.info();
      unavailable = installed == null;
      if (installed == null || _stop) return;
      mode = installed.mode;
      final automatic = !openPage && mode != UpdateMode.manual;
      if (!automatic && !openPage && !ready) return;
      final cache = UpdateCache(installed);
      try {
        final saved = await cache.read();
        if (saved != null) {
          _step(UpdateStep.verifying);
          await _platform.verify(saved);
          release = saved;
          ready = true;
          offer = automatic;
          return;
        }
        ready = false;
      } catch (_) {
        ready = false;
        error = 'Файл обновления не прошёл проверку';
        await cache.discard();
        return;
      }
      if (!automatic || _stop) return;
      final age = _clock().millisecondsSinceEpoch - installed.checkedAt;
      if (installed.checkedAt == 0 ||
          age < 0 ||
          age >= const Duration(days: 1).inMilliseconds) {
        await _check(installed);
      }
      if (release == null || _stop) return;
      offer = true;
      if (mode == UpdateMode.unmetered &&
          await _platform.unmetered() &&
          !_stop) {
        await _download(automatic: true);
      }
    }, 'Не удалось проверить обновления Velum');
    final version = release?.version;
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
    if (installed == null || ready || !_foreground) return;
    await _execute(
      UpdateStep.checking,
      () => _check(installed),
      'Не удалось получить список выпусков с GitHub',
    );
  }

  Future<void> _check(AndroidBuild installed) async {
    _step(UpdateStep.checking);
    await _platform.markChecked();
    if (_stop) return;
    final body = await _http.releases();
    if (_stop) return;
    final next = newestAndroidRelease(
      body,
      installedVersion: installed.version,
      abi: installed.abi,
    );
    release = next;
    if (next == null) note = 'Подходящих новых APK нет';
  }

  Future<void> download() async {
    if (build == null || release == null || ready || !_foreground) return;
    await _execute(
      UpdateStep.downloading,
      () => _download(automatic: false),
      'Не удалось скачать и проверить APK',
    );
  }

  Future<void> _download({required bool automatic}) async {
    final selected = release!;
    final cache = UpdateCache(build!);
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
      note = null;
    } catch (_) {
      if (!_cancelled) {
        error = step == UpdateStep.verifying
            ? 'Файл обновления не прошёл проверку'
            : 'Загрузка прервана. Попробуйте ещё раз.';
      }
    } finally {
      if (!ready) await cache.discard();
    }
  }

  Future<void> discard() async {
    final installed = build;
    if (installed == null || !ready) return;
    await _execute(UpdateStep.opening, () async {
      await UpdateCache(installed).discard();
      ready = false;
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
