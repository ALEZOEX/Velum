import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:crypto/crypto.dart' as crypto;
import 'package:flutter/foundation.dart';

import 'android_source_apps.dart';
import 'geo_file_match.dart';
import 'imports.dart';
import 'linux_console.dart';
import 'linux_service.dart';
import 'models.dart';
import 'process_picker.dart';
import 'route_dataset.dart';
import 'route_exchange.dart';
import 'route_feeds.dart';
import 'route_profiles.dart';
import 'route_rules.dart';
import 'source_app_policy.dart';
import 'subscription_agent.dart';
import 'subscription_discovery.dart';
import 'subscription_metadata.dart';
import 'subscription_parse.dart';
import 'subscription_privacy.dart';
import 'subscription_header_routing.dart';
import 'subscription_response.dart';
import 'subscription_routing.dart';
import 'subscription_source.dart';
import 'subscription_review.dart';
import 'system_proxy.dart';
import 'unique_json.dart';
import 'windows_service_install.dart';
import 'wireguard.dart';
import 'xray_subscription.dart' show subscriptionTransportDigest;
export 'models.dart';
export 'system_proxy.dart';

part 'android_proxy_check.dart';

const defaultSettings = <String, dynamic>{
  'theme': 'dark',
  'themeId': 'velum-acid-violet',
  'patternId': 'topography',
  'patternIntensity': 68,
  'desktopLayout': 'compact',
  'language': 'ru',
  'mode': 'proxy',
  'mtu': 1400,
  'ipv6': true,
  'dns': 'https://1.1.1.1/dns-query',
  'directDns': 'local',
  'geoAutoUpdate': false,
  'routeFeeds': <String, String>{},
  'routeMode': 'global',
  'routeProfile': defaultRouteProfile,
  'routeProfiles': <Map<String, dynamic>>[],
  'rules': <Map<String, dynamic>>[],
  'fragment': false,
  'reconnect': false,
  'proxyPort': 2080,
  'interface': '',
  'autoConnect': false,
  'autostart': false,
  'minimizeToTray': true,
  'systemProxy': false,
};
const _networkKeys = {
  'mode',
  'mtu',
  'ipv6',
  'dns',
  'directDns',
  'routeMode',
  'rules',
  'fragment',
  'reconnect',
  'proxyPort',
  'interface',
};

class WindowsServiceUnavailable extends FormatException {
  const WindowsServiceUnavailable(super.message);
}

enum GuardJournal { absent, pinned, selected, stale, unconfirmed }

enum GuardFilter { match, mismatch, unavailable, unconfirmed, journalChanged }

typedef GuardReading = ({
  GuardJournal state,
  bool managed,
  String? generation,
});
const unknownGuard = (
  state: GuardJournal.unconfirmed,
  managed: false,
  generation: null,
);
typedef GuardResult = ({
  GuardReading reading,
  GuardFilter filter,
  bool confirmed,
  GuardAuthorizationFailure? authorization,
});

enum LinuxServiceState {
  notInstalled,
  installedStopped,
  running,
  unavailable,
  checkError,
}

typedef DaemonRequest = Future<Map<String, dynamic>> Function(
  String path,
  Map<String, dynamic>? body,
);
typedef ProxyListenerProbe = Future<bool> Function(int port);

class _ExitSnapshot {
  _ExitSnapshot(this.vpnRequested, this.protectionExpected);
  final bool? vpnRequested;
  final bool protectionExpected;
}

String? _verifiedGeoData((Uint8List, String) input) {
  final (bytes, digest) = input;
  if (crypto.sha256.convert(bytes).toString() != digest.toLowerCase()) {
    return null;
  }
  return base64Encode(bytes);
}

/// One replacement attempt. Cancelling releases its slot synchronously, even
/// when an HTTP response or parser result is already queued for delivery.
class SubscriptionCheck {
  bool _cancelled = false;
  bool get cancelled => _cancelled;
  HttpClient? _http;
  VoidCallback? _release;

  void cancel() {
    _cancelled = true;
    _finish();
    _http?.close(force: true);
    _http = null;
  }

  void _finish() {
    _release?.call();
    _release = null;
  }
}

class VelumClient extends ChangeNotifier {
  VelumClient({
    Directory? directory,
    Uri? apiBase,
    this.proxyManager,
    this.daemonRequest,
    this.proxyListenerProbe,
    LinuxServiceController? linuxServiceController,
    this._linuxConsole,
  }) : androidVpn = false,
       _pickWireGuard = null,
       directory =
           directory ??
           Directory(
             Platform.environment['VELUM_CONFIG_DIR'] ??
                 '${Platform.environment['HOME'] ?? Platform.environment['USERPROFILE']}/.config/velum',
           ),
       apiBase = apiBase ?? Uri.parse('http://127.0.0.1:27841/v1/'),
       _linuxServiceController =
           linuxServiceController ?? LinuxServiceController();

  /// Android owns the tunnel and provides app-private storage. There is no
  /// loopback service, bearer token, or desktop proxy to manage.
  VelumClient.android({
    required this.directory,
    required DaemonRequest request,
    this._pickWireGuard,
  }) : androidVpn = true,
       daemonRequest = request,
       proxyListenerProbe = null,
       apiBase = Uri(),
       _linuxServiceController = LinuxServiceController() {
    settings.addAll(_androidSettings);
  }

  static const _androidSettings = {
    'mode': 'tun',
    'minimizeToTray': false,
    'systemProxy': false,
    'autostart': false,
  };
  final bool androidVpn;
  final Future<String?> Function()? _pickWireGuard;

  GeoRevision get geoRevision => GeoRevision.read(settings);
  List<RouteDataset> _datasets = const [];
  List<RouteDataset> get datasets => _datasets;
  bool get catalogAvailable => daemonRequest != null || _token.isNotEmpty;
  RouteCatalog get routeCatalog => {
    for (final type in ['geoip', 'geosite'])
      type: {
        for (final entry in _datasets)
          if (entry.installed && entry.type == type) entry.name,
      },
  };

  int _catalogRevision = 0;
  Future<void>? _catalogTask;

  Subscription? _subscription(String? id) =>
      id == null || _closing || _disposed
          ? null
          : subscriptions.where((s) => s.id == id).firstOrNull;

  late final _providerGeo = SubscriptionGeoQueue(
    current: _subscription,
    load: refreshRouteCatalog,
    entries: () => datasets,
    changed: notifyListeners,
  );

  bool preparingSubscriptionGeo(String id) => _providerGeo.busy(id);
  String subscriptionGeoError(String id) => _providerGeo.error(id);

  // Old desktop services can still connect regular profiles. They cannot
  // confirm the source of a request or its ordered subscription rules.
  bool get supportsSubscriptionRouting =>
      androidVpn ||
      (status['profileSourceSupported'] == true &&
          status['activeRuleDigest'] is String &&
          status['connectionPending'] is bool);

  // The service can be preparing a new request before its transport exists,
  // or retaining a retry target after the previous transport has failed.
  bool get _pendingSession =>
      !androidVpn && status['connectionPending'] == true;

  bool get pendingDesktopConnection =>
      _pendingSession && (state == 'disconnected' || state == 'error');

  bool get canChangeSourcePolicy => androidVpn
      ? state == 'disconnected' || state == 'error'
      : state == 'disconnected' && !_pendingSession;

  // Called in the serialized write, before taking its rollback snapshot.
  // Neither an old poll nor an answer racing a new command can authorize
  // dropping the local policy of a still-owned service request.
  Future<void> _confirmIdleService() async {
    const changed = FormatException(
      'Состояние службы изменилось. Отключите VPN и повторите действие.',
    );
    if (_closing || _disposed || !canChangeSourcePolicy) throw changed;
    final revision = ++_daemonRevision;
    final aware = supportsSubscriptionRouting;
    final Map<String, dynamic> fresh;
    try {
      fresh = await _request('status');
    } catch (_) {
      throw const FormatException(
        'Не удалось проверить состояние службы. Правила сохранены без изменений.',
      );
    }
    if (_closing || _disposed || revision != _daemonRevision) throw changed;
    _apply(fresh);
    if (!canChangeSourcePolicy || (aware && !supportsSubscriptionRouting)) {
      notifyListeners();
      throw changed;
    }
  }

  Future<void> prepareSubscriptionGeo(Subscription source) =>
      supportsSubscriptionRouting && subscriptions.contains(source)
      ? _providerGeo.prepare(source, automatic: false)
      : Future.value();

  // A manual import can precede the first daemon startup. Retain the intent
  // only on that exact in-memory source. Deletion, replacement and reopening
  // the GUI must never turn old data into a new network request.
  final _deferredGeo = Expando<bool>();
  bool _hasDeferredGeo = false;

  void _prepareProviderGeo(String id, {bool allowDeferral = true}) {
    final sub = _subscription(id);
    if (sub == null || subscriptionGeoIds(sub).isEmpty) return;
    if (!androidVpn && (state == 'offline' || !supportsSubscriptionRouting)) {
      if (allowDeferral) {
        _deferredGeo[sub] = true;
        _hasDeferredGeo = true;
      }
      return;
    }
    _deferredGeo[sub] = null;
    unawaited(_providerGeo.prepare(sub, automatic: true));
  }

  void _resumeImportedGeo() {
    if (!_hasDeferredGeo || !canChangeSourcePolicy || !supportsSubscriptionRouting) {
      return;
    }
    _hasDeferredGeo = false;
    for (final source in subscriptions.toList()) {
      if (_deferredGeo[source] != true) continue;
      _deferredGeo[source] = null;
      unawaited(_providerGeo.prepare(source, automatic: true));
    }
  }

  /// Approval freezes one local copy. Updating a feed cannot authorize
  /// additional direct routes or remove an existing block rule.
  Future<void> setSubscriptionRouting(
    Subscription source, {
    required bool enabled,
  }) async {
    void validate() {
      if (_closing ||
          _disposed ||
          !canChangeSourcePolicy ||
          updatingSubscriptions.contains(source.id) ||
          !subscriptions.contains(source)) {
        throw const FormatException(
          'Отключите VPN и откройте актуальную версию правил.',
        );
      }
    }
    if (busy) throw const FormatException('Дождитесь завершения операции.');
    validate();
    busy = true;
    notifyListeners();
    try {
      if (!androidVpn && enabled && !supportsSubscriptionRouting) {
        throw const FormatException(
          'Обновите службу Velum для правил подписки.',
        );
      }
      final policy = source.suggestedRouting;
      if (enabled) {
        if (policy == null || source.unsupportedRouting) {
          throw const FormatException('Нет совместимых правил подписки.');
        }
        if (usesDatasets(policy.rules)) await refreshRouteCatalog();
        validate();
        storedSubscriptionRouting(policy.toJson());
        routeRules(policy.rules, android: androidVpn, catalog: routeCatalog);
      }
      await _mutate(
        () {
          if (enabled && !supportsSubscriptionRouting) {
            throw const FormatException(
              'Обновите службу Velum для правил подписки.',
            );
          }
          subscriptions[subscriptions.indexOf(source)] = source.copyWith(
            approvedRouting: enabled ? policy : null,
            replaceApproval: true,
          );
        },
        validate: validate,
        changesSourcePolicy: () => true,
        forgetAndroidSource: _sourceMarker(source.id),
      );
    } finally {
      busy = false;
      notifyListeners();
    }
  }

  bool get supportsProcessRouteGuard =>
      !androidVpn && status['processRouteGuard'] == true;

  /// Validate identities on Android while the write is serialized. They
  /// remain local to this approval. Never save them as a global VPN policy.
  Future<void> setAndroidSourceApps(
    Subscription source,
    String mode,
    Map<String, String> identities,
  ) async {
    void validate() {
      if (!androidVpn ||
          _closing ||
          _disposed ||
          !canChangeSourcePolicy ||
          updatingSubscriptions.contains(source.id) ||
          source.approvedRouting == null ||
          !identical(_subscription(source.id), source)) {
        throw const FormatException(
          'Отключите VPN и откройте актуальную версию правил.',
        );
      }
    }

    if (busy) throw const FormatException('Дождитесь завершения операции.');
    validate();
    final checked = AndroidSourceApps(mode, identities);
    busy = true;
    notifyListeners();
    try {
      await _mutate(
        () {
          subscriptions[subscriptions.indexOf(source)] = source.copyWith(
            androidApps: checked,
          );
        },
        validate: validate,
        validateAndroidApps: checked,
        forgetAndroidSource: _sourceMarker(source.id),
      );
    } finally {
      busy = false;
      notifyListeners();
    }
  }

  static const linuxTunUdpLeaseNotice =
      'Для правил приложений в TUN обновите службу и ядро Velum для Linux. Служба не подтвердила защиту при повторном использовании UDP-порта.';

  static const linuxServiceOwnerNotice =
      'Служба не подтвердила, что распознаёт ваши приложения в TUN. Установите службу из нового комплекта Velum для Linux.';

  static const windowsTunOwnerNotice =
      'Для правил приложений в TUN обновите службу и ядро Velum для Windows или уберите правила приложений. Служба не подтвердила проверку владельца UDP-порта.';

  bool get _windowsDesktop => !androidVpn && usesWindowsService;

  bool get _linuxDesktop =>
      Platform.isLinux && !androidVpn && !usesWindowsService;

  bool get supportsLinuxService => _linuxDesktop;

  // The dialog can stay open across API polls and tray commands. Recheck
  // at dispatch, even if an action was enabled when the dialog opened.
  bool get linuxServiceReadOnly =>
      _closing || _disposed || _selecting || protectionMayBeActive || disconnecting;

  static bool _supportsLinuxTunUdpLease(Map<String, dynamic> data) {
    final version = data['linuxTunUdpLeaseVersion'];
    return version is int && version == 2;
  }

  bool get needsLinuxTunUdpUpdate =>
      _linuxDesktop && !_supportsLinuxTunUdpLease(status);

  static String? _linuxTunProcessNotice(Map<String, dynamic> data) {
    if (!_supportsLinuxTunUdpLease(data)) return linuxTunUdpLeaseNotice;
    final version = data['linuxServiceOwnerVersion'];
    if (data['serviceMode'] == 'systemd' && !(version is int && version == 1)) {
      return linuxServiceOwnerNotice;
    }
    return null;
  }

  static bool _supportsWindowsTunOwner(Map<String, dynamic> data) {
    final version = data['windowsTunOwnerVersion'];
    return version is int && version == 2;
  }

  String? get tunProcessUpdateNotice {
    if (_windowsDesktop && !_supportsWindowsTunOwner(status)) {
      return windowsTunOwnerNotice;
    }
    return _linuxDesktop ? _linuxTunProcessNotice(status) : null;
  }

  static const _processGuardNotice =
      'Режим «Выбранные» недоступен. Служба не подтвердила блокировку соединений неизвестных процессов.';

  void _requireSourceAppSupport(SourceAppPolicy apps) {
    if (androidVpn ||
        !(usesWindowsService || Platform.isLinux) ||
        settings['mode'] != 'tun') {
      throw const FormatException(
        'Для правил приложений подписки включите режим TUN на ПК.',
      );
    }
    final notice = tunProcessUpdateNotice;
    if (apps.mode != SourceAppMode.provider && notice != null) {
      throw FormatException(notice);
    }
    if (apps.mode == SourceAppMode.only && !supportsProcessRouteGuard) {
      throw const FormatException(_processGuardNotice);
    }
    if (!supportsSubscriptionRouting) {
      throw const FormatException(
        'Обновите службу Velum для правил приложений подписки.',
      );
    }
  }

  /// A local choice belongs to the exact approval shown by the editor.
  /// It never mutates the downloaded rules or reconnects the service.
  Future<void> setSourceApps(Subscription source, SourceAppPolicy apps) async {
    void validate() {
      if (_closing ||
          _disposed ||
          !canChangeSourcePolicy ||
          updatingSubscriptions.contains(source.id) ||
          source.approvedRouting == null ||
          !identical(_subscription(source.id), source)) {
        throw const FormatException(
          'Отключите VPN и откройте актуальную версию правил.',
        );
      }
      _requireSourceAppSupport(apps);
    }

    if (busy) throw const FormatException('Дождитесь завершения операции.');
    validate();
    busy = true;
    notifyListeners();
    try {
      // Revalidate against this OS even for a policy built by another caller.
      final checked = SourceAppPolicy(
        apps.mode,
        apps.processes,
        windows: usesWindowsService,
      );
      effectiveSourceRouting(source.approvedRouting!, checked);
      if (_linuxDesktop) {
        for (final path in checked.processes) {
          if (await linuxProcessPath(path) != path) {
            throw const FormatException('Выберите исполняемый файл заново.');
          }
          validate();
        }
      }
      await _mutate(
        () {
          subscriptions[subscriptions.indexOf(source)] = source.copyWith(
            sourceApps: checked,
          );
        },
        validate: validate,
        changesSourcePolicy: () => true,
      );
    } finally {
      busy = false;
      notifyListeners();
    }
  }

  void _forgetCatalog() {
    _preparedGeo = null;
    _providerGeo.clear();
    _lastGeoCheck = null;
    _catalogRevision++;
    _datasets = const [];
    _catalogTask = null;
  }

  DateTime? _lastGeoCheck;
  Future<void>? _geoUpdate;
  String geoUpdateError = '';

  // The trusted revision comes from the authenticated local service. A feed
  // can neither change the catalog nor opt a user into background downloads.
  Future<void> checkGeoUpdates({DateTime? now}) {
    if (_geoUpdate != null) return _geoUpdate!;
    final instant = now ?? DateTime.now();
    if (_closing ||
        busy ||
        !catalogAvailable ||
        settings['geoAutoUpdate'] != true ||
        (_lastGeoCheck != null &&
            instant.difference(_lastGeoCheck!).inHours < 24)) {
      return Future.value();
    }
    _lastGeoCheck = instant;
    return _geoUpdate = _updateInstalledGeo().whenComplete(() {
      _geoUpdate = null;
      if (!_closing) notifyListeners();
    });
  }

  Future<void> _updateInstalledGeo() async {
    geoUpdateError = '';
    try {
      await refreshRouteCatalog();
      for (final entry in _datasets.where(
        (e) => e.installed && e.updateAvailable,
      )) {
        if (_closing ||
            busy ||
            settings['geoAutoUpdate'] != true ||
            !_datasets.any(
              (e) =>
                  e.id == entry.id &&
                  e.sha256 == entry.sha256 &&
                  e.updateAvailable,
            )) {
          return;
        }
        try {
          await refreshRouteCatalog(install: entry.id);
        } on FormatException {
          geoUpdateError =
              'Не все обновления установлены. Проверьте версии наборов.';
          // Android already rechecks local files before reporting failure.
          if (!_closing && !androidVpn) await refreshRouteCatalog();
        }
      }
    } on FormatException {
      geoUpdateError = 'Не удалось проверить обновления геобаз.';
    }
  }

  /// GET inspects the local inventory. POST requires a pinned ID selected by
  /// the user, a manual subscription import or an opt-in background update.
  Future<void> refreshRouteCatalog({String? install}) =>
      _catalogOperation(install);

  Future<void> importGeoFile(RouteDataset entry, Uint8List bytes) =>
      _catalogOperation(entry.id, file: (entry, bytes));

  Future<void> _catalogOperation(
    String? install, {
    (RouteDataset, Uint8List)? file,
  }) {
    if (_closing) {
      return Future.error(const FormatException('Приложение закрывается.'));
    }
    final pending = _catalogTask;
    if (pending != null) {
      if (install == null) return pending;
      return Future.error(
        const FormatException('Дождитесь обновления каталога.'),
      );
    }
    if (install != null &&
        !_datasets.any(
          (entry) =>
              entry.id == install &&
              entry.canInstall &&
              (file == null || identical(entry, file.$1)),
        )) {
      return Future.error(
        const FormatException('Обновите список геобаз перед загрузкой.'),
      );
    }
    _preparedGeo = null;
    final revision = ++_catalogRevision;
    final task = _loadCatalog(revision, install, file: file).whenComplete(() {
      if (revision == _catalogRevision) {
        _catalogTask = null;
        notifyListeners();
      }
    });
    _catalogTask = task;
    return task;
  }

  Future<Map<String, dynamic>> _geoRequest(
    GeoRevision revision, {
    String? install,
    String? data,
  }) {
    final version = revision.override;
    final path = data != null
        ? 'geodata/import'
        : install == null && !androidVpn && version != null
        ? 'geodata?revision=$version'
        : 'geodata';
    return _request(
      path,
      install != null || androidVpn && version != null
          ? {'id': ?install, 'revision': ?version, 'data': ?data}
          : null,
    ).timeout(const Duration(seconds: 25));
  }

  // Staging must never publish candidate rows to rule editors or callbacks.
  Future<List<RouteDataset>> _inspectGeo(
    GeoRevision revision, {
    String? install,
    String? data,
  }) async {
    try {
      final reply = await _geoRequest(revision, install: install, data: data);
      if (reply.containsKey('error')) throw const FormatException();
      return RouteDataset.parse(reply);
    } catch (_) {
      throw FormatException(
        install == null
            ? 'Не удалось проверить версию геобаз. Проверьте службу.'
            : 'Не удалось установить и проверить $install. Версия не изменена.',
      );
    }
  }

  GeoRevisionPlan? _preparedGeo;
  GeoRevisionPlan? get preparedGeo =>
      identical(_preparedGeo?.entries, _datasets) ? _preparedGeo : null;

  static const _staleGeo = FormatException(
    'Каталог или подключение изменились. Подготовьте версию ещё раз.',
  );

  /// Returns the number of files still needed, or null on user cancellation.
  /// A file request is strictly local, including when a pack is incomplete.
  Future<int?> prepareGeoRevision({
    required bool Function() current,
    required void Function(String) progress,
    ({Uint8List bytes, Future<bool> Function(List<String>) confirm})? offline,
  }) async {
    if (_catalogTask != null || _geoUpdate != null || busy || _closing) {
      throw const FormatException('Дождитесь завершения операции.');
    }
    _preparedGeo = null;
    final token = ++_catalogRevision;
    final session = diagnosticSession;
    final source = geoRevision;
    final target = source.alternative;
    final snapshot = datasets;
    void validate() {
      if (_closing ||
          busy ||
          token != _catalogRevision ||
          session != diagnosticSession ||
          geoRevision != source ||
          !current()) {
        throw _staleGeo;
      }
    }

    validate();
    final active = await _inspectGeo(source);
    validate();
    verifyGeoInventory(active, source, previous: snapshot, sameInstalled: true);
    var rows = await _inspectGeo(target);
    validate();
    final plan = GeoRevisionPlan(source, target, snapshot, rows);
    final files = <String, Uint8List>{};
    if (offline != null) {
      // Validate the entire pack before confirmation or the first cache write.
      // Only titles are shared with the confirmation UI, never the byte copies.
      const mismatch = FormatException(
        'Файл не совпадает с выбранной версией геобаз. Проверьте версию и целостность файла.',
      );
      try {
        for (final file in await matchGeoFiles(rows, offline.bytes)) {
          if (!plan.requiredIds.contains(file.entry.id)) throw mismatch;
          files[file.entry.id] = file.bytes;
        }
      } on FormatException {
        throw mismatch;
      }
      validate();
      final titles = [
        for (final row in rows)
          if (files.containsKey(row.id) && !row.installed) row.title,
      ];
      if (!await offline.confirm(titles)) return null;
      validate();
    }
    for (final id in plan.requiredIds) {
      final row = rows.firstWhere((e) => e.id == id);
      if (row.installed || offline != null && !files.containsKey(id)) continue;
      if (!row.canInstall) throw FormatException('Набор $id недоступен.');
      progress(id);
      // matchGeoFiles returned private, digest-checked copies. Send these
      // exact bytes for the service to verify again under the target pin.
      String? data;
      if (offline != null) {
        final bytes = files[id]!;
        try {
          data = bytes.length > 32768
              ? await compute(base64Encode, bytes)
              : base64Encode(bytes);
        } catch (_) {
          throw const FormatException('Не удалось подготовить файл геобазы.');
        }
      }
      validate();
      final next = await _inspectGeo(target, install: id, data: data);
      validate();
      verifyGeoInventory(next, target, previous: rows);
      if (!next.any((e) => e.id == id && e.installed)) {
        throw FormatException('Служба не подтвердила установку $id.');
      }
      rows = next;
    }
    final remaining = rows
        .where((row) => plan.requiredIds.contains(row.id) && !row.installed)
        .length;
    if (remaining > 0) return remaining;
    plan.verifyReady(active, rows);
    _preparedGeo = plan;
    notifyListeners();
    return 0;
  }

  Future<void> activateGeoRevision(
    GeoRevisionPlan plan, {
    required bool Function() current,
  }) async {
    if (busy ||
        state != 'disconnected' ||
        _pendingSession ||
        _closing ||
        _catalogTask != null ||
        _geoUpdate != null) {
      throw const FormatException(
        'Отключите VPN и дождитесь завершения операций.',
      );
    }
    if (!identical(plan, preparedGeo)) throw _staleGeo;
    final token = ++_catalogRevision;
    final session = diagnosticSession;
    final original = settings;
    bool valid() =>
        !_closing &&
        state == 'disconnected' &&
        !_pendingSession &&
        token == _catalogRevision &&
        session == diagnosticSession &&
        identical(plan, preparedGeo) &&
        geoRevision == plan.source &&
        identical(settings, original) &&
        current();
    if (!valid()) throw _staleGeo;
    busy = true;
    notifyListeners();
    try {
      final active = await _inspectGeo(plan.source);
      if (!valid()) throw _staleGeo;
      final ready = await _inspectGeo(plan.target);
      if (!valid()) throw _staleGeo;
      plan.verifyReady(active, ready);
      await _queueWrite(() async {
        if (!valid()) throw _staleGeo;
        final fresh = await _request('status');
        if (!valid() ||
            fresh['state'] != 'disconnected' ||
            fresh['serviceMode'] != status['serviceMode'] ||
            (!androidVpn &&
                (fresh['connectionPending'] == true ||
                    (supportsSubscriptionRouting &&
                        fresh['connectionPending'] != false)))) {
          throw _staleGeo;
        }
        final next = {...settings}..remove('geoRevision');
        if (plan.target.override case final version?) {
          next['geoRevision'] = version;
        }
        final saved = await _save(
          document: {..._document(), 'settings': next},
          current: valid,
        );
        if (!saved) throw _staleGeo;
        settings = next;
        _forgetCatalog();
        _datasets = ready;
        geoUpdateError = '';
        _afterSave();
      });
    } on FormatException {
      rethrow;
    } catch (_) {
      throw const FormatException('Не удалось сохранить выбор версии геобаз.');
    } finally {
      _preparedGeo = null;
      busy = false;
      notifyListeners();
    }
  }

  Future<void> _loadCatalog(
    int revision,
    String? install, {
    (RouteDataset, Uint8List)? file,
  }) async {
    final session = diagnosticSession;
    final active = geoRevision;
    // A daemon replacement can change the default pin between the user's
    // confirmation and the POST, even for IDs sharing identical file bytes.
    final expected = install == null
        ? null
        : _datasets.firstWhere((entry) => entry.id == install);
    String? data;
    // Local failures leave the active inventory intact. Hash and encode the
    // same bounded snapshot, without blocking the UI on multi-MiB inputs.
    if (file != null) {
      final (entry, bytes) = file;
      if (bytes.length != entry.size) {
        throw FormatException(DatasetIssue.integrity.message);
      }
      final input = (Uint8List.fromList(bytes), entry.sha256);
      try {
        data = bytes.length > 32768
            ? await compute(_verifiedGeoData, input)
            : _verifiedGeoData(input);
      } catch (_) {
        throw const FormatException('Не удалось проверить файл геобазы.');
      }
      if (data == null) throw FormatException(DatasetIssue.integrity.message);
      if (_closing ||
          revision != _catalogRevision ||
          session != diagnosticSession) {
        throw const FormatException('Обновите список геобаз перед установкой.');
      }
    }
    String? failure;
    try {
      final response = await _geoRequest(active, install: install, data: data);
      if ((androidVpn || file != null) && response.containsKey('error')) {
        failure = switch (response['error']) {
          'cache' => DatasetIssue.cache.message,
          'integrity' => DatasetIssue.integrity.message,
          'invalid' => DatasetIssue.invalid.message,
          'download' => 'Не удалось скачать геобазу. Проверьте подключение.',
          'timeout' => 'Время ожидания геобаз истекло. Повторите попытку.',
          _ => null,
        };
        throw const FormatException();
      }
      final entries = RouteDataset.parse(response);
      // Legacy daemons can advertise an earlier default catalog. They
      // cannot serve an opted-in snapshot, or make it the default.
      if (active != GeoRevision.standard ||
          entries.any(
            (row) =>
                row.version == GeoRevision.updated.version ||
                row.installedVersion == GeoRevision.updated.version,
          )) {
        verifyGeoInventory(entries, active);
      }
      if (expected != null &&
          !entries.any(
            (e) =>
                e.id == expected.id &&
                e.installed &&
                !e.updateAvailable &&
                e.size == expected.size &&
                e.count == expected.count &&
                e.version == expected.version &&
                e.sha256 == expected.sha256 &&
                (file == null ||
                    (e.installedVersion == expected.version &&
                        e.installedSha256 == expected.sha256)),
          )) {
        throw const FormatException('Служба не подтвердила установку.');
      }
      if (_closing ||
          revision != _catalogRevision ||
          active != geoRevision ||
          (file != null && session != diagnosticSession)) {
        throw StateError('Stale inventory');
      }
      _datasets = entries;
    } catch (_) {
      if (revision == _catalogRevision) {
        _datasets = const [];
        // Never restore cached metadata after a failed write. A read-only
        // scan must verify the active revision again, including its access.
        if (androidVpn &&
            install != null &&
            !_closing &&
            session == diagnosticSession) {
          try {
            await _loadCatalog(revision, null);
          } on FormatException {
            // A failed scan invalidates the inventory. For online updates
            // retain the cache diagnosis. Only local imports can identify
            // a problem with the specific file the user just selected.
            if (file == null || failure == null) rethrow;
          }
          if (revision == _catalogRevision && session != diagnosticSession) {
            _datasets = const [];
          }
        }
      }
      if (failure != null) throw FormatException(failure);
      throw FormatException(
        install == null
            ? 'Каталог геобаз недоступен. Проверьте подключение и версию службы.'
            : 'Не удалось установить и проверить набор. Обновите список и повторите загрузку.',
      );
    }
  }

  bool get _posixDesktop =>
      !androidVpn && (Platform.isLinux || Platform.isMacOS);
  final Directory directory;
  final Uri apiBase;
  final DaemonRequest? daemonRequest;
  final ProxyListenerProbe? proxyListenerProbe;
  final LinuxServiceController _linuxServiceController;

  Future<LinuxInstallMode> linuxInstallMode() =>
      _linuxServiceController.installationMode();

  LinuxConsole? _linuxConsole;
  bool _consoleChanging = false;
  bool _serviceChanging = false;
  bool get changingLinuxConsole => _consoleChanging;
  SystemProxyManager? proxyManager;
  SystemProxyStatus systemProxyStatus = SystemProxyStatus.disabled;

  bool get systemProxySupported => proxyManager?.isSupported ?? false;
  String get systemProxyUnsupportedReason =>
      proxyManager?.unsupportedReason ?? '';
  String get systemProxyEnvironment => proxyManager?.environmentName ?? '';
  final List<Profile> profiles = [];
  final List<Subscription> subscriptions = [];
  String lastImportSummary = '';

  // Follow the exact saved revision, even if another import finishes next.
  // Never serialize discovery results or retain a deleted subscription.
  final _discovery = Expando<String>();
  String? discoveryMessage(Subscription source) => _discovery[source];
  final Set<String> updatingSubscriptions = {};
  final Set<String> _checkingSubscriptions = {};
  final Map<String, DateTime> _lastAutoAttempt = {};
  final List<Map<String, dynamic>> logs = [];
  Map<String, dynamic> settings = Map<String, dynamic>.from(defaultSettings);
  Map<String, dynamic> status = {};
  int selected = 0;
  String exclusions = '';
  String state = 'offline';
  String mode = '';
  String message = '';
  String _androidActionError = '';
  bool busy = false;
  bool _selecting = false;
  bool get selectingProfile => _selecting;
  bool pinging = false;
  Timer? _timer;
  Timer? _desktopCheckExpiry;
  bool _statusPaused = false;
  bool _statusTimerStarted = false;
  Timer? _subscriptionTimer;
  bool _disposed = false;
  bool _polling = false;
  bool _closing = false;
  bool _forgettingWireGuard = false;
  // The service and Flutter have separate private recovery files. Guard the
  // interval from native invalidation through the durable local edit.
  bool _editingAndroidRecovery = false;
  Future<void>? _initialization;
  Future<void>? _shutdownFuture;
  _ExitSnapshot? _exitSnapshot;
  bool _exitDaemonFinished = false;
  LinuxConsole? _exitConsole;
  Future<void> _proxyWork = Future<void>.value();
  Future<void> _connectionWork = Future<void>.value();
  final Set<HttpClient> _httpClients = {};
  final Set<Future<void>> _refreshTasks = {};
  Future<void>? _autoUpdateWork;
  int _proxyRevision = 0;
  int _daemonRevision = 0;
  int _connectionRevision = 0;
  _AndroidCheck? _androidCheck;
  int _routeRevision = 0;
  int _preferenceRevision = 0;
  bool? _pendingProxyPreference;
  bool? _vpnRequested;
  String? _pendingProfileFingerprint;
  RouteProfile? _digestPolicy;
  SourceAppPolicy? _digestApps;
  GeoRevision? _digestRevision;
  String _expectedRuleDigest = '';
  // Two providers may use the same URI under different policies. Keep the
  // active marker in the service's accepted request, never in the backup.
  ({String fingerprint, String? source})? _sessionOwner;
  static String _sourceMarker(String? id) => id == null
      ? 'local'
      : crypto.sha256.convert(utf8.encode(id)).toString().substring(0, 16);
  bool _recoveryPending = true;
  String? _lastProxyAttempt;
  String _proxyError = '';

  /// Completes once all already accepted proxy intents have been reconciled.
  Future<void> get proxyIdle async {
    while (true) {
      final work = _proxyWork;
      await work;
      if (identical(work, _proxyWork)) return;
    }
  }

  String _token = '';
  String _storageError = '';
  Future<void> _writes = Future<void>.value();
  File get _file => File('${directory.path}/profiles.json');
  File get _tokenFile {
    final override = Platform.environment['VELUM_TOKEN_FILE'];
    if (override != null && override.isNotEmpty) return File(override);
    if (Platform.isWindows) {
      final programData = Platform.environment['ProgramData'];
      if (programData != null && programData.isNotEmpty) {
        final shared = File('$programData\\Velum\\token');
        if (shared.existsSync()) return shared;
      }
    }
    return File('${directory.path}/token');
  }

  bool get running => state == 'running';
  bool get connecting => state == 'connecting' || state == 'reconnecting';
  bool get disconnecting =>
      state == 'disconnecting' || (busy && _vpnRequested == false);
  // During a background retry Android still owns the previous profile.
  bool get profileSelectionLocked =>
      _editingAndroidRecovery || _profileCommandInFlight;
  bool get _profileCommandInFlight =>
      busy ||
      _selecting ||
      _pendingSession ||
      (androidVpn && (connecting || disconnecting || state == 'offline'));
  bool get proxyInboundActive => running && (mode == 'proxy' || mode.isEmpty);
  String get engineState =>
      status['engineState'] as String? ?? (running ? 'running' : 'stopped');
  String get serviceMode => status['serviceMode'] as String? ?? 'console';
  bool get managedByService =>
      serviceMode == 'windows-service' || serviceMode == 'systemd';
  bool get verified => status['verified'] == true;
  bool get tunAllowed => state != 'offline' && status['tunAllowed'] == true;
  int? get latencyMs => status['latencyMs'] as int?;
  int get uptimeSeconds => status['uptimeSeconds'] as int? ?? 0;
  DateTime? get connectedAt =>
      DateTime.tryParse(status['connectedAt'] as String? ?? '');
  int? get uploadTotal => status['uploadTotal'] as int?;
  int? get downloadTotal => status['downloadTotal'] as int?;
  int? get uploadRate => status['uploadRate'] as int?;
  int? get downloadRate => status['downloadRate'] as int?;
  String get activeProfile => status['activeProfile'] as String? ?? '';
  // A refresh may remove the active URI and leave the first remaining
  // profile selected locally. The service still owns the original session.
  bool get activeProfileMismatch =>
      (running || connecting) &&
      activeProfile.isNotEmpty &&
      (profiles.isEmpty || !_matchesActive(profiles[selected]));

  bool _matchesActiveSource(Profile profile) {
    final owner = _sessionOwner;
    return profile.fingerprint == activeProfile &&
        (owner == null ||
            _sourceMarker(profile.subscriptionId) == owner.source);
  }

  bool _matchesActive(Profile profile) {
    if (!_matchesActiveSource(profile)) return false;
    if (androidVpn || profile.subscriptionId == null) return true;
    final source = _subscription(profile.subscriptionId);
    final approved = source?.approvedRouting;
    if (source == null || approved == null) return true;
    final apps = source.sourceApps;
    if (apps.mode != SourceAppMode.provider &&
        (mode != 'tun' ||
            tunProcessUpdateNotice != null ||
            (apps.mode == SourceAppMode.only && !supportsProcessRouteGuard))) {
      return false;
    }
    if (!supportsSubscriptionRouting ||
        status['activeSource'] != _sourceMarker(profile.subscriptionId)) {
      return false;
    }
    // Approved lists are immutable. Reuse the digest across traffic polls.
    final revision = geoRevision;
    if (!identical(approved, _digestPolicy) ||
        !identical(apps, _digestApps) ||
        revision != _digestRevision) {
      _expectedRuleDigest = subscriptionRuleDigest(
        effectiveSourceRouting(approved, apps),
        revision,
      );
      _digestApps = apps;
      _digestPolicy = approved;
      _digestRevision = revision;
    }
    return status['activeRuleDigest'] == _expectedRuleDigest;
  }

  bool get usingSubscriptionRouting =>
      running &&
      activeProfile.isNotEmpty &&
      profiles.isNotEmpty &&
      !activeProfileMismatch &&
      _subscription(profiles[selected].subscriptionId)?.approvedRouting != null;

  bool get subscriptionRoutingUnconfirmed =>
      !androidVpn &&
      activeProfileMismatch &&
      profiles.isNotEmpty &&
      _matchesActiveSource(profiles[selected]) &&
      _subscription(profiles[selected].subscriptionId)?.approvedRouting != null;

  bool isActiveSubscription(String id) {
    if (!running && !connecting) return false;
    final owner = _sessionOwner;
    if (owner == null) {
      return profiles.elementAtOrNull(selected)?.subscriptionId == id;
    }
    if (owner.source != null) return owner.source == _sourceMarker(id);
    return profiles.any(
      (p) => p.subscriptionId == id && p.fingerprint == owner.fingerprint,
    );
  }

  void _trackSessionOwner(Profile? accepted) {
    if (state == 'disconnected' || state == 'error') {
      _sessionOwner = null;
      return;
    }
    if ((!running && !connecting) || activeProfile.isEmpty) return;
    final reported = status['activeSource'];
    if (reported is String && reported.isNotEmpty) {
      _sessionOwner = (fingerprint: activeProfile, source: reported);
      return;
    }
    if (!androidVpn && !supportsSubscriptionRouting) {
      _sessionOwner = null;
      return;
    }
    // Older accepted requests do not carry the source marker. A successful
    // explicit switch can still resolve an ambiguous session in this process.
    if (accepted != null && accepted.fingerprint == activeProfile) {
      _sessionOwner = (
        fingerprint: activeProfile,
        source: _sourceMarker(accepted.subscriptionId),
      );
      return;
    }
    if (_sessionOwner?.fingerprint == activeProfile) return;
    // A legacy Android request has no provider marker. After A rotates its
    // link, B can be the sole remaining provider of the old URI. Do not bind
    // A's live tunnel to B's policy just because the hash is now unique.
    final sources = {
      for (final p in profiles)
        if (p.fingerprint == activeProfile) p.subscriptionId,
    };
    _sessionOwner = (
      fingerprint: activeProfile,
      source: sources.length == 1 && (!androidVpn || sources.single == null)
          ? _sourceMarker(sources.single)
          : null,
    );
  }

  int indexOf(Profile profile) => profiles.indexWhere(
    (p) => p.id == profile.id && p.subscriptionId == profile.subscriptionId,
  );
  @override
  void notifyListeners() {
    if (!_disposed) {
      super.notifyListeners();
    }
  }

  Future<void> initialize() {
    if (_closing || _disposed) return Future<void>.value();
    return _initialization ??= _initialize();
  }

  Future<void> _backupBeforeMigration(List<int> bytes) async {
    final backup = File('${directory.path}/profiles.v1.backup.json');
    Future<FileSystemEntityType> type() =>
        FileSystemEntity.type(backup.path, followLinks: false);

    final initial = await type();
    List<int>? partial;
    if (initial == FileSystemEntityType.file) {
      // Older versions could leave an empty or truncated file. Only repair
      // an exact prefix of this source. Preserve other migrations' backups.
      if (await backup.length() >= bytes.length) return;
      final previous = await backup.readAsBytes();
      if (previous.length >= bytes.length ||
          !listEquals(previous, bytes.sublist(0, previous.length))) {
        return;
      }
      // The source is already validated JSON. If the remaining bytes are
      // all whitespace, the earlier copy contains the entire document.
      if (bytes.skip(previous.length).every((byte) => byte <= 32)) return;
      partial = previous;
    } else if (initial != FileSystemEntityType.notFound) {
      throw const FileSystemException('Недопустимый файл резервной копии.');
    }

    final staging = await directory.createTemp('.velum-v1-');
    final tmp = File('${staging.path}/backup');
    try {
      await _privateWrite(tmp, bytes);
      if (await type() != initial ||
          (partial != null &&
              !listEquals(await backup.readAsBytes(), partial))) {
        throw const FileSystemException('Резервная копия изменилась.');
      }
      await tmp.rename(backup.path);
    } finally {
      if (await tmp.exists()) await tmp.delete();
      await staging.delete();
    }
  }

  Future<void> _loadProfiles() async {
    try {
      if (await FileSystemEntity.isLink(directory.path) ||
          await FileSystemEntity.isLink(_file.path)) {
        throw const FileSystemException('Недопустимый путь к профилям.');
      }
      await _prepareDirectory();
      if (await _file.exists()) {
        final bytes = await _file.readAsBytes();
        if (bytes.length > 4 * maxImportBytes) {
          throw const FormatException('Файл профилей слишком большой.');
        }
        final document = _validatedDocument(
          decodeUniqueJson(
            utf8.decode(bytes),
            invalidMessage: 'Локальный файл профилей повреждён.',
            duplicateMessage: 'В файле профилей есть повторяющиеся поля.',
          ),
        );
        _applyDocument(document);
        if (document['migrated'] == true) {
          await _backupBeforeMigration(bytes);
          await _save();
        }
      }
    } on FormatException catch (error) {
      message = error.message;
      _storageError = error.message;
    } catch (_) {
      message =
          'Не удалось прочитать локальные профили. Проверьте каталог Velum.';
      _storageError = message;
    }
  }

  Future<void> _initialize() async {
    // An edit submitted during startup must see the loaded document or its
    // read error. Keep platform requests outside the storage queue.
    await _queueWrite(_loadProfiles);
    if (_closing) return;
    if (!androidVpn) {
      if (_posixDesktop) await _ensureClientToken();
      try {
        _token = (await _tokenFile.readAsString()).trim();
      } catch (_) {
        if (message.isEmpty) {
          message =
              'Служба ещё не настроена. Выполните scripts/init-client.py.';
        }
      }
      if (_closing) return;
      proxyManager ??= await createSystemProxyManager(
        configDirectory: directory,
      );
    }
    if (_closing) return;
    await refresh();
    if (_closing) return;
    _startTimers();
    if (settings['autoConnect'] == true &&
        state == 'disconnected' &&
        !_pendingSession &&
        profiles.isNotEmpty) {
      await reconnect();
    } else if (usesDatasets(settings['rules']) ||
        (supportsSubscriptionRouting &&
            subscriptions.any((s) => subscriptionGeoIds(s).isNotEmpty))) {
      try {
        await refreshRouteCatalog();
      } on FormatException catch (error) {
        if (message.isEmpty) message = error.message;
      }
    }
    notifyListeners();
  }

  // Android owns the tunnel. Pause only the UI's periodic status requests,
  // leaving explicit refreshes and scheduled subscription checks available.
  void pauseAndroidStatusPolling(bool paused) {
    if (!androidVpn || _closing || _statusPaused == paused) return;
    _statusPaused = paused;
    if (paused) {
      _timer?.cancel();
      _timer = null;
    } else if (_statusTimerStarted) {
      _startStatusTimer();
    }
  }

  void _startStatusTimer() {
    _timer?.cancel();
    if (_statusPaused) return;
    _timer = Timer.periodic(
      const Duration(seconds: 3),
      (_) => unawaited(refresh()),
    );
  }

  void _startTimers() {
    _statusTimerStarted = true;
    _startStatusTimer();
    _subscriptionTimer?.cancel();
    unawaited(checkGeoUpdates());
    _subscriptionTimer = Timer.periodic(const Duration(minutes: 1), (_) {
      unawaited(checkGeoUpdates());
      unawaited(checkSubscriptionUpdates());
    });
  }

  List<Profile> filteredProfiles({
    String query = '',
    String? subscriptionId,
    bool favoritesOnly = false,
    String sort = 'name',
  }) {
    final needle = query.toLowerCase().trim();
    final result = profiles
        .where(
          (p) =>
              (subscriptionId == null || p.subscriptionId == subscriptionId) &&
              (!favoritesOnly || p.favorite) &&
              (needle.isEmpty ||
                  '${p.name} ${p.server} ${p.protocol}'.toLowerCase().contains(
                    needle,
                  )),
        )
        .toList();
    switch (sort) {
      case 'latency':
        result.sort(
          (a, b) => (a.latencyMs ?? 1 << 30).compareTo(b.latencyMs ?? 1 << 30),
        );
      case 'protocol':
        // Reading protocol parses the URI. Do it once per visible profile.
        if (result.length > 1) {
          final keys = Map<Profile, String>.identity();
          for (final profile in result) {
            keys[profile] = '${profile.protocol} ${profile.name}';
          }
          result.sort((a, b) => keys[a]!.compareTo(keys[b]!));
        }
      case 'original':
        break;
      default:
        result.sort(
          (a, b) => a.name.toLowerCase().compareTo(b.name.toLowerCase()),
        );
    }
    return result;
  }

  // The local core owns wg-quick parsing and X25519 validation. It returns
  // only the numeric endpoint. Never send these credentials to a provider.
  Future<Profile> _checkedWireGuard(String source) async {
    if (source.length > wireGuardLimit ||
        utf8.encode(source).length > wireGuardLimit) {
      throw const FormatException('Файл WireGuard больше 64 КиБ.');
    }
    if (!isWireGuardText(source) ||
        source.trimLeft().toLowerCase().startsWith('wireguard://') ||
        (androidVpn
            ? daemonRequest == null
            : InternetAddress.tryParse(apiBase.host)?.isLoopback != true)) {
      throw const FormatException('Для WireGuard нужен локальный файл .conf.');
    }
    final result = await _request('wireguard', {'config': source});
    final endpoint = result['endpoint'];
    if (result.length != 1 ||
        endpoint is! String ||
        endpoint.length > 64 ||
        !RegExp(r'^[0-9a-fA-F.:\[\]]+$').hasMatch(endpoint)) {
      throw const FormatException('Служба не подтвердила профиль WireGuard.');
    }
    final payload = base64Url.encode(utf8.encode(source)).replaceAll('=', '');
    return storedWireGuard('wireguard://$endpoint/$payload');
  }

  Future<void> importWireGuard(String source, {String? title}) async {
    if (androidVpn) throw const FormatException(wireGuardFileOnly);
    await _storeWireGuard(await _checkedWireGuard(source), title: title);
  }

  // Only the Android document picker can supply a private configuration.
  // Discard late results if the user closed the import dialog.
  Future<bool> importWireGuardFile({required bool Function() current}) async {
    final pick = _pickWireGuard;
    if (pick == null) throw const FormatException(wireGuardFileOnly);
    final source = await pick();
    if (_closing || !current() || source == null) return false;
    final profile = await _checkedWireGuard(source);
    if (_closing || !current()) return false;
    return _storeWireGuard(profile, current: current);
  }

  Future<bool> _storeWireGuard(
    Profile profile, {
    String? title,
    bool Function()? current,
  }) async {
    lastImportSummary = '';
    if (_closing) return false;
    return _queueWrite(() async {
      if (_closing || current?.call() == false) return false;
      if (profiles.any((p) => p.id == profile.id || p.uri == profile.uri)) {
        throw const FormatException('Этот профиль WireGuard уже добавлен.');
      }
      if (profiles.length >= maxProfiles) {
        throw const FormatException('Лимит — 500 профилей.');
      }
      final candidate = title == null
          ? profile
          : profile.copyWith(name: _cleanTitle(title), customName: true);
      final selectNew =
          androidVpn && !busy && (state == 'disconnected' || state == 'error');
      // The dialog may close during the private temporary write. Keep the
      // candidate out of the live list until its final rename is authorized.
      final next = _document();
      (next['profiles'] as List).add(candidate.toJson());
      if (selectNew) next['selected'] = profiles.length;
      if (!await _save(document: next, current: current)) return false;
      profiles.add(candidate);
      if (selectNew) selected = profiles.length - 1;
      _afterSave();
      notifyListeners();
      return true;
    });
  }

  // A null override keeps the saved format, including an explicit opt-out.
  // Only an explicit return to automatic mode clears both preferences.
  Subscription _sourceForRequest(
    Subscription source, {
    String? userAgent,
    bool? fullXray,
    required bool resetSourceFormat,
  }) {
    final reset = resetSourceFormat && fullXray == null;
    return source.copyWith(
      userAgent: userAgent,
      fullXray: reset ? false : fullXray,
      originalOnly: reset ? false : fullXray == null ? null : !fullXray,
    );
  }

  Future<void> importText(
    String text, {
    String? title,
    String? userAgent,
    bool? fullXray,
    bool resetSourceFormat = false,
  }) async {
    lastImportSummary = '';
    if (utf8.encode(text).length > maxImportBytes) {
      throw const FormatException('Данные больше 1 МБ.');
    }
    if (isWireGuardText(text)) {
      throw const FormatException(wireGuardFileOnly);
    }
    final payload = unwrapImport(text);
    final source = subscriptionSource(payload);
    if (source != null) {
      final agentError = validateSubscriptionAgent(userAgent);
      if (agentError != null) throw FormatException(agentError);
      final id = 'sub-${stableId(payload)}';
      final existing = subscriptions.where((s) => s.id == id).firstOrNull;
      final initial =
          existing ??
          Subscription(
            id: id,
            url: payload,
            title: _cleanTitle(title ?? source.host),
          );
      final fetched = await _fetchSubscription(
        _sourceForRequest(
          initial,
          userAgent: userAgent,
          fullXray: fullXray,
          resetSourceFormat: resetSourceFormat,
        ),
        discover: fullXray == null,
        adding: existing == null,
      );
      if (_closing) return;
      late final int index;
      await _mutate(
        () {
          if (index < 0) {
            subscriptions.add(fetched.subscription);
          } else {
            subscriptions[index] = _keepSettings(
              fetched.subscription,
              subscriptions[index],
            ).copyWith(userAgent: userAgent);
          }
          final saved = index < 0 ? subscriptions.last : subscriptions[index];
          _discovery[saved] = fetched.discoveryMessage;
          _replaceSubscriptionProfiles(id, fetched.profiles, existing);
        },
        validate: () {
          index = subscriptions.indexWhere((s) => s.id == id);
          final current = index < 0 ? null : subscriptions[index];
          if (!_sameSubscriptionSource(existing, current)) {
            throw const FormatException(
              'Подписка изменилась во время загрузки. Повторите импорт.',
            );
          }
          if (current != null) {
            final warning = _subscriptionShrinkWarning(id, fetched.profiles.length);
            if (warning != null) throw FormatException(warning);
            _checkFeedTransition(current, fetched.subscription, fetched.profiles,
                discovered: fetched.discovered);
          } else if (subscriptions.length >= 100) {
            throw const FormatException('Лимит — 100 подписок.');
          }
          _checkSubscriptionCapacity(id, fetched.profiles.length);
        },
      );
      lastImportSummary = fetched.subscription.importSummary;
      _prepareProviderGeo(id);
    } else {
      return _saveLocalServers(parseSubscription(payload));
    }
    message = '';
    notifyListeners();
  }

  Future<void> importXrayServers(XrayServerFile file) =>
      _saveLocalServers(file);

  Future<void> _saveLocalServers(SubscriptionImport parsed) async {
    lastImportSummary = '';
    late final List<Profile> additions;
    await _mutate(
      () => profiles.addAll(additions),
      validate: () {
        final identities = profiles
            .where((p) => p.subscriptionId == null)
            .map(parsed.identity)
            .toSet();
        additions = parsed.profiles
            .where((p) => identities.add(parsed.identity(p)))
            .toList();
        if (profiles.length + additions.length > maxProfiles) {
          throw const FormatException('Лимит — 500 профилей.');
        }
      },
    );
    lastImportSummary = parsed.summary(imported: additions.length);
    message = '';
    notifyListeners();
  }

  // A URL-derived ID survives removal and re-import. Check the snapshot
  // inside the write queue, allowing unrelated edits such as a new title.
  bool _sameSubscriptionSource(Subscription? before, Subscription? current) =>
      before?.url == current?.url &&
      before?.userAgent == current?.userAgent &&
      before?.fullXray == current?.fullXray &&
      before?.originalOnly == current?.originalOnly &&
      before?.approvedRouting == current?.approvedRouting &&
      before?.sourceApps == current?.sourceApps &&
      before?.androidApps == current?.androidApps &&
      before?.lastUpdated == current?.lastUpdated &&
      setEquals(before?.hiddenServers, current?.hiddenServers);

  // The user can edit settings while the HTTP request is in flight.
  Subscription _keepSettings(Subscription fetched, Subscription current) =>
      fetched.copyWith(
        title: current.title,
        userAgent: current.userAgent,
        autoUpdate: current.autoUpdate,
        intervalMinutes: current.intervalMinutes,
      );

  Future<
    ({
      Subscription subscription,
      List<Profile> profiles,
      int received,
      int hidden,
      SubscriptionCounts? counts,
      int autoGroups,
      bool discovered,
      String? discoveryMessage,
    })
  >
  _fetchSubscription(
    Subscription subscription, {
    bool adding = false,
    bool preview = false,
    bool discover = false,
    String? replacing,
    SubscriptionCheck? check,
  }) async {
    final source = Uri.parse(subscription.url);
    if (_closing) throw StateError('Velum client is closing');
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 10);
    _httpClients.add(client);
    check?._http = client;
    try {
      final response = await fetchSubscriptionResponse(
        client,
        subscription.fullXray ? xraySubscriptionSource(source) : source,
        subscription.userAgent,
        fullXray: subscription.fullXray,
        detectXray: !subscription.fullXray,
      );
      var discovered = false;
      SubscriptionRoutingResult? expandedPolicy;
      var feed = await parseFetchedSubscription(
        response.body,
        subscription.id,
        hiddenServers: subscription.hiddenServers,
        previousXray: subscription.importFormat?.isXray,
        preview: preview,
        fullXray: subscription.fullXray,
      );
      // Read account data from the original response, even if a second
      // request supplies the transports. HTTP has priority over comments.
      final account = {
        for (final entry in feed.parsed.preamble.entries)
          if (!response.conflictingHeaders.contains(entry.key))
            entry.key: entry.value,
        ...response.headers,
      };
      String? discoveryMessage;
      final search = discover && !_closing && check?.cancelled != true;
      if (search &&
          canDiscoverXray(subscription, source, feed.parsed, account)) {
        try {
          final expanded = await fetchSubscriptionResponse(
            client,
            xraySubscriptionSource(source),
            subscription.userAgent,
            fullXray: true,
          );
          final candidate = await parseFetchedSubscription(
            expanded.body,
            subscription.id,
            fullXray: true,
            preview: preview,
          );
          final rules = resolveSubscriptionRouting(
            header: expanded.headers['routing'],
            embedded: candidate.parsed.routing,
            embeddedUnsupported: candidate.parsed.unsupportedRouting,
          );
          if (isExpandedFeed(feed.parsed, candidate.parsed,
              hasRoutingProposal: rules.routing != null)) {
            _checkSubscriptionCapacity(
              replacing ?? subscription.id,
              candidate.parsed.profiles.length,
            );
            // The compact response is authoritative for account metadata.
            // Optional discovery must not replace the original title, usage
            // or support links with malformed or contradictory values.
            feed = candidate;
            // Routing belongs to the accepted server list, even when only
            // the compact response supplied account metadata.
            expandedPolicy = explainCompactRouting(
              rules,
              response.headers['routing'],
            );
            discovered = true;
            subscription = subscription.copyWith(fullXray: true);
            discoveryMessage = 'Найден и сохранён расширенный список Xray.';
          } else {
            discoveryMessage =
                candidate.parsed.profiles.length <= feed.parsed.profiles.length
                ? 'В ответе Xray серверов не больше, чем в исходном списке.'
                : 'Список Xray не принят. Не все исходные серверы удалось сопоставить.';
          }
        } on FormatException catch (error) {
          // Optional discovery must never discard a valid compact response.
          // Once upgraded, a refresh goes straight to Xray and cannot fall back.
          final reason = safeSubscriptionReviewMessage(error.message);
          discoveryMessage = reason == null
              ? 'Не удалось проверить расширенный список Xray.'
              : 'Список Xray не принят. $reason';
        }
      } else if (search) {
        discoveryMessage = skippedXrayMessage(
          subscription,
          source,
          feed.parsed,
          account,
        );
      }
      final (:parsed, :counts, :hidden) = feed;
      final policy = expandedPolicy ?? resolveSubscriptionRouting(
        header: response.headers['routing'],
        embedded: parsed.routing,
        embeddedUnsupported: parsed.unsupportedRouting,
      );
      String? header(String name) => account[name];
      final info = <String, int>{};
      for (final part in (header('subscription-userinfo') ?? '').split(';')) {
        final pair = part.trim().split('=');
        if (pair.length == 2) {
          final value = int.tryParse(pair[1].trim(), radix: 10);
          if (value != null && value >= 0) {
            info[pair[0].trim()] = value;
          }
        }
      }
      final name = providerTitle(header('profile-title'));
      final expiration = info['expire'];
      final expires =
          expiration != null && expiration > 0 && expiration < 253402300799
          ? DateTime.fromMillisecondsSinceEpoch(expiration * 1000, isUtc: true)
          : null;
      return (
        subscription: subscription.copyWith(
          title: subscription.lastUpdated == null ? name : null,
          lastUpdated: DateTime.now().toUtc(),
          intervalMinutes: adding
              ? suggestedUpdateMinutes(header('profile-update-interval'))
              : null,
          // A parsed 200 replaces the whole usage snapshot. Missing or
          // invalid fields and nonpositive expiry mean unknown. Failed
          // responses (including unsolicited 304) keep the old timestamp
          // and snapshot together, with an error on refresh.
          replaceUserInfo: true,
          upload: info['upload'],
          download: info['download'],
          total: info['total'],
          expires: expires,
          error: '',
          importSummary: hidden == 0
              ? parsed.summary()
              : 'Импортировано ${parsed.profiles.length} из ${parsed.received}. '
                    'Пропущено дублей ${parsed.received - parsed.profiles.length - hidden}. '
                    'Скрыто $hidden.',
          importFormat: parsed.format,
          autoTransports: parsed.autoTransports,
          autoTitle: parsed.autoTitle,
          replaceSuggestion: true,
          suggestedRouting: policy.routing,
          unsupportedRouting: policy.unsupportedRouting,
          routingNotice: policy.notice,
          supportUrl: _safeWebUrl(header('support-url')),
          webpageUrl: _safeWebUrl(header('profile-web-page-url')),
          announceText: (header('announce') ?? '').substring(
            0,
            (header('announce') ?? '').length.clamp(0, 4096),
          ),
        ),
        profiles: parsed.profiles,
        received: parsed.received,
        hidden: hidden,
        counts: counts,
        autoGroups: parsed.autoGroups,
        discovered: discovered,
        discoveryMessage: discoveryMessage,
      );
    } finally {
      check?._http = null;
      _httpClients.remove(client);
      if (check?.cancelled != true) client.close(force: true);
    }
  }

  String? _safeWebUrl(String? value) {
    if (value == null || value.length > 4096) {
      return null;
    }
    final uri = Uri.tryParse(value);
    return uri != null &&
            uri.scheme == 'https' &&
            uri.host.isNotEmpty &&
            uri.userInfo.isEmpty
        ? value
        : null;
  }

  // Two subscriptions may share the same URI and assign opposite routing
  // policies. A refresh must never move auto-connect to another source.
  void _keepSelection(
    Profile? before, {
    String? equivalentId,
    int fallback = 0,
  }) {
    if (before == null) {
      selected = 0;
      return;
    }
    final id = equivalentId ?? before.id;
    var sameSource = -1;
    for (var i = 0; i < profiles.length; i++) {
      final row = profiles[i];
      if (row.subscriptionId != before.subscriptionId) continue;
      if (row.id == id) {
        selected = i;
        return;
      }
      if (sameSource < 0) sameSource = i;
    }
    if (sameSource >= 0) {
      selected = sameSource;
      return;
    }
    // Keep a visible row for manual selection. Persist this preference in
    // the same write as the deletion, including on an empty profile list.
    selected = fallback;
    if (settings['autoConnect'] == true) {
      settings = {...settings, 'autoConnect': false};
    }
  }

  String autoConnectRemovalNotice(String? source, {Profile? server}) {
    final current = profiles.elementAtOrNull(selected);
    if (settings['autoConnect'] != true ||
        current == null ||
        current.subscriptionId != source ||
        (server != null &&
            profiles.any(
              (p) => p.subscriptionId == source && p.id != server.id,
            ))) {
      return '';
    }
    return '\n\nАвтоподключение при запуске отключится. '
        'Выберите сервер и включите автоподключение снова в настройках.';
  }

  void _replaceSubscriptionProfiles(
    String id,
    List<Profile> replacements,
    Subscription? previousSource,
  ) {
    final selection = profiles.elementAtOrNull(selected);
    var chosen = selection?.id;
    final previous = <String, Profile>{
      for (final p in profiles.where((p) => p.subscriptionId == id))
        p.providerUri: p,
    };
    // Reserve exact matches before looking for a remote label change.
    // Only one unmatched old and new label for that URI can be paired.
    Map<String, List<Profile>> byEndpoint(Iterable<Profile> entries) {
      final groups = <String, List<Profile>>{};
      for (final p in entries) {
        // Equivalent spellings count as aliases, but a label-only rename
        // below must still preserve the literal connection URI.
        final key = vlessSubscriptionIdentity(p.providerUri)?.$1 ??
            p.uri.split('#').first;
        (groups[key] ??= []).add(p);
      }
      return groups;
    }

    final feedIndex = subscriptions.indexWhere((s) => s.id == id);
    final feed = subscriptions[feedIndex];
    final xray = feed.importFormat?.isXray == true;
    final refreshingXray = xray && previousSource?.importFormat?.isXray == true;
    final incoming = replacements.map((p) => p.uri).toSet();
    final unmatched = Map.of(previous)
      ..removeWhere((uri, _) => incoming.contains(uri));

    final moved = <String, Profile>{};
    // The desktop daemon identifies a live connection by the literal URI.
    // Keep that URI only for an unambiguous equivalent VLESS row. Never
    // extend this to host, SNI or other configuration changes below.
    Profile? liveEquivalent;
    void moveEquivalent(String uri, Profile old) {
      if (previous.containsKey(uri) ||
          moved.containsKey(uri) ||
          unmatched.remove(old.providerUri) == null) {
        return;
      }
      moved[uri] = old;
      if (!androidVpn && (running || connecting) && _matchesActiveSource(old)) {
        liveEquivalent = old;
      }
    }

    // Query order and escaping can change in either direction between
    // Xray and links. Require the same fields and all original labels.
    if (unmatched.isNotEmpty) {
      final matched = matchingVlessRows(
        profiles.where((p) => p.subscriptionId == id),
        replacements,
        allowNewAliases: refreshingXray,
      );
      for (final entry in matched.entries) {
        moveEquivalent(entry.key, entry.value);
      }
    }
    // Reserve equivalent rows before a literal %XX alias can claim the
    // original label through the legacy fragment encoding.
    if (xray) {
      final aliases = legacyXrayAliases(previous.keys, replacements);
      for (final entry in aliases.entries) {
        final old = unmatched.remove(entry.key);
        if (old != null) previous[entry.value] = old;
      }
    }
    if (unmatched.isNotEmpty) {
      final missing = byEndpoint(unmatched.values);
      final added = byEndpoint(
        replacements.where(
          (p) => !previous.containsKey(p.uri) && !moved.containsKey(p.uri),
        ),
      );
      for (final entry in added.entries) {
        final old = missing[entry.key];
        if (old != null &&
            old.length == 1 &&
            entry.value.length == 1 &&
            old.single.uri.split('#').first ==
                entry.value.single.uri.split('#').first) {
          previous[entry.value.single.uri] = old.single;
          unmatched.remove(old.single.providerUri);
        }
      }
    }

    // A changed connection URI needs a fresh identity, even when the
    // old preferences can safely follow the replacement.
    if (xray && unmatched.isNotEmpty) {
      // Count all aliases by decoded endpoint, even those already assigned
      // by exact URI. Within Xray use the same normalized transport keys as
      // ambiguousXraySelection. A format change still needs byte-equal fields.
      Map<String, Profile?> uniqueVless(Iterable<Profile> rows) {
        final targets = <String, Profile?>{};
        for (final p in rows) {
          final key = vlessSubscriptionIdentity(
            p.providerUri,
            compareXrayDefaults: refreshingXray,
          )?.$1;
          if (key == null) continue;
          targets[key] = targets.containsKey(key) ? null : p;
        }
        return targets;
      }

      String rawFields(Profile p) {
        final endpoint = p.providerUri.split('#').first;
        final fields = endpoint.substring(endpoint.indexOf('?') + 1).split('&')
          ..sort();
        return fields.join('&');
      }

      final existing = profiles.where((p) => p.subscriptionId == id);
      final links = uniqueVless(existing);
      for (final entry in uniqueVless(replacements).entries) {
        final p = entry.value;
        final old = links[entry.key];
        if (p == null || old == null) continue;
        if (refreshingXray) {
          moveEquivalent(p.uri, old);
        } else if (!previous.containsKey(p.uri) &&
            !moved.containsKey(p.uri) &&
            rawFields(p) == rawFields(old) &&
            unmatched.remove(old.providerUri) != null) {
          moved[p.uri] = old;
        }
      }

      // Providers can reuse labels across distinct TLS names. Only one
      // endpoint field may rotate for a unique label/SNI pair. Keep the
      // remaining Xray settings byte-identical in both snapshots.
      Map<(String, String), Profile?> uniqueTargets(Iterable<Profile> rows) {
        final targets = <(String, String), Profile?>{};
        for (final p in rows) {
          final label = Uri.parse(p.providerUri).fragment;
          final sni = p.sni.toLowerCase();
          if (label.isEmpty || sni.isEmpty) continue;
          final key = (label, sni);
          targets[key] = targets.containsKey(key) ? null : p;
        }
        return targets;
      }

      final before = uniqueTargets(existing);
      for (final entry in uniqueTargets(replacements).entries) {
        final p = entry.value;
        final old = before[entry.key];
        if (p == null ||
            old == null ||
            previous.containsKey(p.uri) ||
            moved.containsKey(p.uri) ||
            !unmatched.containsKey(old.providerUri)) {
          continue;
        }
        if (!old.uri.startsWith('vless://') || !p.uri.startsWith('vless://')) {
          continue;
        }
        final uri = Uri.parse(p.uri);
        final prior = Uri.parse(old.providerUri);
        if (!uri.hasPort || !prior.hasPort) continue;
        final hostChanged = uri.host != prior.host;
        final portChanged = uri.port != prior.port;
        if (hostChanged == portChanged) continue;
        final restored = uri.replace(host: prior.host, port: prior.port);
        if (restored.toString() == old.providerUri) moved[p.uri] = old;
      }
    }
    // Until the service confirms a switch, either URI may own the session.
    final live = <String>{
      if ((running || connecting) && activeProfile.isNotEmpty) activeProfile,
      ?_pendingProfileFingerprint,
    };
    // A reintroduced label must not create a second row with the live
    // fingerprint. Renaming back is safe when it maps to the same profile.
    if (live.isNotEmpty) {
      for (final old in profiles) {
        if (old.subscriptionId == id &&
            old.providerSuffix != null &&
            incoming.contains(old.uri) &&
            previous[old.uri]?.id != old.id &&
            live.contains(old.fingerprint)) {
          throw const FormatException(
            'Имя активного сервера используется повторно. '
            'Отключитесь и обновите подписку ещё раз.',
          );
        }
      }
    }
    final usedIds = profiles.map((p) => p.id).toSet();
    final next = replacements.map((p) {
      final old = previous[p.uri];
      if (old == null) {
        final source = moved[p.uri];
        if (source != null && identical(source, liveEquivalent)) return source;
        // A renamed row can retain the ID of a label that later reappears.
        var id = p.id;
        for (var n = 2; !usedIds.add(id); n++) {
          id = '${p.id}-$n';
        }
        if (source == null) return p.copyWith(id: id);
        if (source.id == chosen) chosen = id;
        return p.copyWith(
          id: id,
          name: source.customName ? source.name : p.name,
          customName: source.customName,
          favorite: source.favorite,
        );
      }
      // The service hashes the full URI, including the display label.
      // Keep that URI for the live session only when the prefix is identical.
      final keepUri =
          live.isNotEmpty &&
          old.uri != p.uri &&
          live.contains(old.fingerprint) &&
          old.uri.split('#').first == p.uri.split('#').first;
      return p.copyWith(
        uri: keepUri ? old.uri : p.uri,
        providerSuffix: keepUri
            ? p.uri.substring(p.uri.split('#').first.length)
            : null,
        id: old.id,
        name: old.customName ? old.name : p.name,
        customName: old.customName,
        favorite: old.favorite,
        latencyMs: old.latencyMs,
        lastChecked: old.lastChecked,
      );
    }).toList();
    // A live desktop URI must keep its exact daemon fingerprint. Bind the
    // provider's membership to the row we actually keep, but only after an
    // unambiguous transport and label match. Other aliases may still use the
    // provider spelling. Do not retain memberships removed by this refresh.
    if (liveEquivalent != null && feed.autoTransports.isNotEmpty) {
      final i = next.indexWhere((p) => identical(p, liveEquivalent));
      if (i >= 0) {
        final offered = _transportDigest(replacements[i]);
        final kept = _transportDigest(next[i]);
        if (kept != offered && feed.autoTransports.contains(offered)) {
          final hashes = {...feed.autoTransports, kept};
          if (!next.any((p) => _transportDigest(p) == offered)) {
            hashes.remove(offered);
          }
          final updated = feed.copyWith(autoTransports: hashes);
          subscriptions[feedIndex] = updated;
          _discovery[updated] = _discovery[feed];
        }
      }
    }
    final insertion = profiles.indexWhere((p) => p.subscriptionId == id);
    profiles.removeWhere((p) => p.subscriptionId == id);
    if (profiles.length + next.length > maxProfiles) {
      throw const FormatException('Лимит — 500 профилей.');
    }
    profiles.insertAll(
      insertion < 0 || insertion > profiles.length
          ? profiles.length
          : insertion,
      next,
    );
    _keepSelection(selection, equivalentId: chosen);
  }

  // Validate in the write queue before changing any rows. Rolling back a
  // rejected replacement would recreate unrelated subscriptions and expire
  // their pending reviews.
  void _checkSubscriptionCapacity(String id, int incoming) {
    final retained = profiles.where((p) => p.subscriptionId != id).length;
    if (retained + incoming > maxProfiles) {
      throw const FormatException('Лимит — 500 профилей.');
    }
  }

  bool _ambiguousSelection(
    Subscription current,
    Subscription next,
    List<Profile> incoming,
  ) {
    final row = profiles.elementAtOrNull(selected);
    return row != null &&
        row.subscriptionId == current.id &&
        current.importFormat?.isXray == true &&
        next.importFormat?.isXray == true &&
        ambiguousXraySelection(
          row,
          profiles.where((p) => p.subscriptionId == current.id),
          incoming,
        );
  }

  // A larger feed can still lose the selected server. Validate inside
  // the write queue. Explicit review can approve such a change.
  void _checkFeedTransition(
    Subscription current,
    Subscription next,
    List<Profile> incoming, {
    required bool discovered,
  }) {
    if (_losesAuto(current, next, incoming)) {
      throw const FormatException(missingProviderAutoMessage);
    }
    if (_ambiguousSelection(current, next, incoming)) {
      throw const FormatException(ambiguousSelectionMessage);
    }
    final changingFormat = (current.importFormat?.isXray == true) !=
        (next.importFormat?.isXray == true);
    if (!discovered && !changingFormat) return;
    final saved = profiles.where((p) => p.subscriptionId == current.id).toList();
    if (saved.isEmpty) return;
    final retained = {
      for (final p in incoming) p.providerUri,
      for (final p in matchingVlessRows(saved, incoming).values) p.providerUri,
    };
    if (!saved.every((p) => retained.contains(p.providerUri))) {
      throw const FormatException(
        'В полном списке Xray изменились или пропали сохранённые серверы. '
        'Прежний список оставлен. Проверьте ответ подписки перед заменой.',
      );
    }
  }

  // The server screen repaints during every probe. Profile instances are
  // immutable, and this weak cache cannot keep removed credentials alive.
  static final _transportDigests = Expando<String>();
  static final _autoKeys = Expando<String>();

  String _transportDigest(Profile profile) => _transportDigests[profile] ??=
      subscriptionTransportDigest(profile.providerUri);

  List<Profile> providerAutoCandidates(Subscription source) {
    if (source.autoTransports.isEmpty || !subscriptions.contains(source)) {
      return const [];
    }
    final unique = <String, Profile>{};
    for (final p in profiles) {
      if (p.subscriptionId != source.id) continue;
      final digest = _transportDigest(p);
      if (!source.autoTransports.contains(digest)) continue;
      // Deduplicate only *after* exact membership validation. The selected
      // live URI and another label can use different spellings of TCP defaults.
      final key = _autoKeys[p] ??= vlessSubscriptionIdentity(
            p.providerUri,
            compareXrayDefaults: true,
          )?.$1 ??
          digest;
      if (!unique.containsKey(key) || profiles.elementAtOrNull(selected) == p) {
        unique[key] = p;
      }
    }
    return unique.values.toList(growable: false);
  }

  /// Never forward a saved custom agent, credentials or provider settings to
  /// a replacement URL. A single-use approval commits the response as seen.
  Future<SubscriptionReview> previewSubscriptionReplacement(
    Subscription source,
    String newUrl, {
    SubscriptionCheck? check,
  }) async {
    final link = newUrl.trim();
    final uri = subscriptionSource(link);
    if (link.length > 8192 ||
        link.contains(RegExp(r'[\s\\\x00-\x1f\x7f]')) ||
        uri == null ||
        uri.host.isEmpty ||
        uri.host.contains('%') ||
        uri.authority.contains('@') ||
        uri.port < 1 ||
        uri.port > 65535) {
      throw const FormatException('Введите HTTPS-ссылку на подписку.');
    }
    return _reviewSubscription(
      source,
      Subscription(
        id: 'sub-${stableId(link)}',
        url: link,
        title: source.title,
        autoUpdate: source.autoUpdate,
        intervalMinutes: source.intervalMinutes,
      ),
      replacement: true,
      check: check,
    );
  }

  /// Compare a provider response with the saved list. No request or preview
  /// changes the feed, even when testing a different User-Agent. Approval
  /// commits the exact rows shown, without another network round trip.
  Future<SubscriptionReview> previewSubscription(
    Subscription source, {
    String? userAgent,
    bool? fullXray,
    bool resetSourceFormat = false,
  }) async {
    final invalid = validateSubscriptionAgent(userAgent);
    if (invalid != null) throw FormatException(invalid);
    return _reviewSubscription(
      source,
      _sourceForRequest(
        source,
        userAgent: userAgent,
        fullXray: fullXray,
        resetSourceFormat: resetSourceFormat,
      ),
      discover: resetSourceFormat && fullXray == null,
    );
  }

  Future<SubscriptionReview> _reviewSubscription(
    Subscription source,
    Subscription request, {
    bool replacement = false,
    bool discover = false,
    SubscriptionCheck? check,
  }) async {
    final id = source.id;
    int currentIndex() {
      final index = subscriptions.indexWhere((s) => identical(s, source));
      if (replacement) {
        if (check?.cancelled == true) {
          throw const FormatException('Проверка отменена.');
        }
        if (busy ||
            _pendingSession ||
            (state != 'disconnected' && state != 'error') ||
            (source.approvedRouting != null && !canChangeSourcePolicy)) {
          throw const FormatException('Сначала отключите VPN.');
        }
        if (subscriptions.any(
          (s) =>
              s.id == request.id ||
              Uri.parse(s.url).removeFragment() ==
                  Uri.parse(request.url).removeFragment(),
        )) {
          throw const FormatException('Эта ссылка уже добавлена.');
        }
      }
      if (_closing ||
          _disposed ||
          index < 0 ||
          updatingSubscriptions.contains(id)) {
        throw const FormatException(
          'Подписка изменилась или обновляется. Проверьте ответ заново.',
        );
      }
      return index;
    }

    currentIndex();
    if (check?._release != null || !_checkingSubscriptions.add(id)) {
      throw const FormatException('Проверка этой подписки уже идёт.');
    }

    final attempt = check ?? SubscriptionCheck();
    attempt._release = () => _checkingSubscriptions.remove(id);
    try {
      List<(String, String)> contents() => [
        for (final p in profiles)
          if (p.subscriptionId == id) (p.id, p.uri),
      ];
      final before = contents();
      final result = await _fetchSubscription(
        request,
        preview: true,
        discover: replacement || discover,
        replacing: replacement ? source.id : null,
        check: attempt,
      );
      currentIndex();
      // Editing a server can preserve both its ID and the number of profiles.
      // Favourites and local names are merged separately during replacement.
      final counts = result.counts!;
      final age = Stopwatch()..start();
      bool selectionLost() => !replacement &&
          _ambiguousSelection(source, result.subscription, result.profiles);
      String notice() {
        if (selectionLost()) {
          return '\n\nНе удалось сопоставить выбранный сервер. '
              'После замены выберите сервер заново.'
              '${autoConnectRemovalNotice(id)}';
        }
        return replacement || result.profiles.isEmpty
            ? autoConnectRemovalNotice(id)
            : '';
      }
      final removalNotice = notice();
      return SubscriptionReview(
        removalNotice: removalNotice,
        routingNotice: result.subscription.routingNotice,
        current: before.length,
        received: result.received,
        hidden: result.hidden,
        imported: result.profiles.length,
        withSni: counts.withSni,
        tcp: counts.tcp,
        xhttp: counts.xhttp,
        format: result.subscription.importFormat!,
        userAgentChanged: source.userAgent != request.userAgent,
        autoGroups: result.autoGroups,
        removesAuto: _losesAuto(source, result.subscription, result.profiles),
        onApply: () async {
          await _mutate(
            () {
              subscriptions[currentIndex()] = result.subscription;
              _discovery[result.subscription] = result.discoveryMessage;
              if (replacement) {
                final chosen = profiles.elementAtOrNull(selected);
                final offset = profiles.indexWhere((p) => p.subscriptionId == id);
                profiles.removeWhere((p) => p.subscriptionId == id);
                final start = offset < 0 ? profiles.length : offset;
                profiles.insertAll(start, result.profiles);
                _keepSelection(chosen, fallback: start);
              } else {
                if (selectionLost() && settings['autoConnect'] == true) {
                  settings = {...settings, 'autoConnect': false};
                }
                _replaceSubscriptionProfiles(id, result.profiles, source);
              }
            },
            changesSourcePolicy: () =>
                replacement && source.approvedRouting != null,
            forgetAndroidSource: replacement ? _sourceMarker(id) : null,
            validate: () {
              // Validation runs on both sides of the Android recovery
              // acknowledgement. Never cache a slot across that await.
              currentIndex();
              if (age.elapsed > const Duration(minutes: 5) ||
                  removalNotice != notice() ||
                  !listEquals(before, contents())) {
                throw const FormatException('Проверьте ответ подписки ещё раз.');
              }
              _checkSubscriptionCapacity(id, result.profiles.length);
              if (replacement) {
                final ids = profiles.where((p) => p.subscriptionId != id).map((p) => p.id).toSet();
                if (result.profiles.isEmpty || result.profiles.any((p) => !ids.add(p.id))) {
                  throw const FormatException('Невозможно заменить серверы подписки.');
                }
              }
            },
          );
          _prepareProviderGeo(request.id);
        },
      );
    } finally {
      // A cancelled attempt may already have been replaced by a newer one.
      attempt._finish();
    }
  }

  // Removing the Auto row does not necessarily reduce the server count.
  // Never reuse its old members with a new response. A deliberate review
  // can accept the new provider list without Auto.
  bool _losesAuto(
    Subscription previous,
    Subscription next,
    List<Profile> incoming,
  ) {
    if (previous.autoTransports.isEmpty) return false;
    if (next.autoTransports.isEmpty) return true;
    // Membership describes the entire reply. A local exclusion can hide every
    // new member while the count of visible servers remains unchanged.
    if (next.hiddenServers.isEmpty ||
        incoming.any((p) => next.autoTransports.contains(_transportDigest(p)))) {
      return false;
    }
    return providerAutoCandidates(previous).isNotEmpty;
  }

  // Check inside the write queue. Only a reviewed HTTPS response may
  // remove rows by reducing the saved count, even after a manual refresh.
  String? _subscriptionShrinkWarning(
    String id,
    int after, {
    bool automatic = false,
  }) {
    final before = profiles.where((p) => p.subscriptionId == id).length;
    if (after >= before) return null;
    final action = automatic ? 'Автообновление' : 'Обновление';
    return '$action получило меньше серверов ($after вместо $before). '
        'Проверьте ответ подписки.';
  }

  Future<void> updateSubscription(String id) =>
      _refreshSubscription(id, automatic: false);

  Future<void> _refreshSubscription(String id, {required bool automatic}) async {
    if (_closing || updatingSubscriptions.contains(id)) {
      return;
    }
    final initial = subscriptions.where((s) => s.id == id).firstOrNull;
    if (initial == null) {
      return;
    }
    int currentIndex() => subscriptions.indexWhere(
      (s) =>
          s.id == id &&
          (!automatic || s.autoUpdate) &&
          _sameSubscriptionSource(initial, s),
    );

    String? warning;
    updatingSubscriptions.add(id);
    notifyListeners();
    try {
      final fetched = await _fetchSubscription(initial, discover: !automatic);
      if (_closing) return;
      late final int index;
      await _mutate(
        () {
          if (index < 0) return;
          final current = subscriptions[index];
          warning = _subscriptionShrinkWarning(
            id,
            fetched.profiles.length,
            automatic: automatic,
          );
          if (warning != null) {
            subscriptions[index] = current.copyWith(
              error: warning,
              declinedReply: DeclinedReply(
                received: fetched.received,
                hidden: fetched.hidden,
                imported: fetched.profiles.length,
                format: fetched.subscription.importFormat!,
              ),
            );
            return;
          }
          subscriptions[index] = _keepSettings(fetched.subscription, current);
          _discovery[subscriptions[index]] = fetched.discoveryMessage;
          _replaceSubscriptionProfiles(id, fetched.profiles, current);
        },
        validate: () {
          index = currentIndex();
          if (index >= 0) {
            _checkSubscriptionCapacity(id, fetched.profiles.length);
            // A smaller feed is recorded as a declined reply in the mutation.
            if (_subscriptionShrinkWarning(id, fetched.profiles.length) == null) {
              _checkFeedTransition(subscriptions[index], fetched.subscription,
                  fetched.profiles, discovered: fetched.discovered);
            }
          }
        },
      );
      if (!automatic && warning != null) message = warning!;
      if (index >= 0 && warning == null && (!automatic || settings['geoAutoUpdate'] == true)) {
        _prepareProviderGeo(id, allowDeferral: !automatic);
      }
    } catch (error) {
      if (_closing) return;
      final text = error is FormatException
          ? error.message
          : 'Не удалось загрузить подписку. Сохранённые серверы оставлены.';
      var stale = false;
      await _mutate(() {
        final index = currentIndex();
        stale = index < 0;
        if (!stale) {
          subscriptions[index] = subscriptions[index].copyWith(error: text);
        }
      });
      if (stale) return;
      message = text;
      rethrow;
    } finally {
      updatingSubscriptions.remove(id);
      notifyListeners();
    }
    // Report the rejected refresh to the caller without saving its error twice.
    if (!automatic && warning != null) throw FormatException(warning!);
  }

  Future<void> updateAllSubscriptions() async {
    var failures = 0;
    for (final id in subscriptions.map((s) => s.id).toList()) {
      try {
        await updateSubscription(id);
      } catch (_) {
        failures++;
      }
    }
    if (failures > 0) {
      message =
          'Не удалось обновить подписок: $failures. Сохранённые серверы оставлены.';
      notifyListeners();
    }
  }

  Future<void> checkSubscriptionUpdates({DateTime? now}) {
    if (_closing || _disposed) return Future.value();
    return _autoUpdateWork ??= _updateDueSubscriptions(now ?? DateTime.now())
        .whenComplete(() => _autoUpdateWork = null);
  }

  Future<void> _updateDueSubscriptions(DateTime tick) async {
    // Keep the last successful import date intact. A failed or partial feed
    // must not be fetched every minute for the rest of the session.
    final active = {for (final s in subscriptions) if (s.autoUpdate) s.id};
    _lastAutoAttempt.removeWhere((id, _) => !active.contains(id));
    for (final sub in List<Subscription>.of(subscriptions)) {
      if (_closing || _disposed) return;
      bool recent(DateTime? t) =>
          t != null && tick.difference(t).inMinutes < sub.intervalMinutes;
      if (!sub.autoUpdate ||
          !subscriptions.contains(sub) ||
          updatingSubscriptions.contains(sub.id) ||
          _checkingSubscriptions.contains(sub.id) ||
          recent(sub.lastUpdated) ||
          recent(_lastAutoAttempt[sub.id])) {
        continue;
      }
      _lastAutoAttempt[sub.id] = tick;
      try {
        await _refreshSubscription(sub.id, automatic: true);
      } catch (_) {
        // The per-source error is reported by _refreshSubscription.
      }
    }
  }

  Future<void> configureSubscription(
    String id, {
    String? title,
    String? userAgent,
    bool? autoUpdate,
    int? intervalMinutes,
  }) async {
    final agentError = validateSubscriptionAgent(userAgent);
    if (agentError != null) throw FormatException(agentError);
    if (intervalMinutes != null &&
        (intervalMinutes < 15 || intervalMinutes > 10080)) {
      throw const FormatException(
        'Интервал обновления — от 15 минут до 7 дней.',
      );
    }
    // The form can be submitted while a replacement or another edit owns
    // the write queue. Bind all settings, including the User-Agent, to
    // the immutable subscription that was visible at submission.
    final source = _subscription(id);
    late final int index;
    await _mutate(
      () {
        subscriptions[index] = subscriptions[index].copyWith(
          title: title == null ? null : _cleanTitle(title),
          userAgent: userAgent,
          autoUpdate: autoUpdate,
          intervalMinutes: intervalMinutes,
        );
      },
      validate: () {
        index = subscriptions.indexWhere((s) => identical(s, source));
        if (index < 0) {
          throw const FormatException(
            'Подписка изменилась. Откройте настройки заново.',
          );
        }
      },
    );
  }

  Future<void> removeSubscription(String id) {
    // A previous edit or refresh can still be queued when the user confirms
    // deletion. The same source ID may already identify a different list by
    // the time the write lock and any status request have completed.
    final source = _subscription(id);
    final notice = autoConnectRemovalNotice(id);
    List<Profile> rows() =>
        profiles.where((p) => p.subscriptionId == id).toList();
    final before = rows();
    return _mutate(
      () {
        subscriptions.removeWhere((s) => s.id == id);
        final chosen = profiles.elementAtOrNull(selected);
        profiles.removeWhere((p) => p.subscriptionId == id);
        _keepSelection(chosen);
      },
      changesSourcePolicy: () => source?.approvedRouting != null,
      // The serialized write can run after startup loads a source that is
      // not visible at the time the command is enqueued.
      forgetAndroidSource: _sourceMarker(id),
      validate: () {
        if (isActiveSubscription(id) ||
            _pendingSession ||
            (androidVpn && (busy || connecting || disconnecting)) ||
            (!androidVpn &&
                (_pendingProfileFingerprint != null ||
                    source?.approvedRouting != null &&
                        (!canChangeSourcePolicy || busy)))) {
          throw const FormatException('Сначала отключите VPN.');
        }
        // A startup command can be queued by ID before profiles are loaded.
        // Only a request against an existing feed has a revision to compare.
        if (source != null &&
            (!identical(_subscription(id), source) ||
                !listEquals(before, rows()) ||
                autoConnectRemovalNotice(id) != notice)) {
          throw const FormatException(
            'Подписка изменилась. Проверьте выбор перед удалением.',
          );
        }
      },
    );
  }

  int _existingProfile(String id) {
    final index = profiles.indexWhere((profile) => profile.id == id);
    if (index < 0) {
      throw StateError('Профиль уже удалён или обновлён.');
    }
    return index;
  }

  Future<void> select(int index) async {
    RangeError.checkValidIndex(index, profiles);
    final id = profiles[index].id;
    await _mutate(() {
      selected = _existingProfile(id);
    });
  }

  Future<bool> selectAutomatic(
    Profile source,
    Profile target, {
    required bool Function() allowed,
  }) async {
    final session = diagnosticSession;
    final initialState = state;
    var index = -1;
    try {
      await _mutate(
        () => selected = index,
        validate: () {
          final current = profiles.elementAtOrNull(selected);
          index = profiles.indexWhere((p) => p.id == target.id);
          if (_closing ||
              profileSelectionLocked ||
              session != diagnosticSession ||
              state != initialState ||
              current?.id != source.id ||
              current?.uri != source.uri ||
              index < 0 ||
              profiles[index].uri != target.uri ||
              !allowed()) {
            throw const _StaleAutomaticChoice();
          }
        },
      );
      return true;
    } on _StaleAutomaticChoice {
      return false;
    }
  }

  Future<void> activateProfile(int index) {
    if (_closing || profileSelectionLocked) return Future<void>.value();
    RangeError.checkValidIndex(index, profiles);
    if (index == selected && !activeProfileMismatch) {
      return Future<void>.value();
    }
    if (!running) return androidVpn ? _selectWhileIdle(index) : select(index);
    return _connectionCommand(true, candidate: profiles[index]);
  }

  // Selecting while disconnected writes profiles.json without executing a
  // connection command. Own that interval across tab changes too. Do not
  // turn it into a fictitious VPN connection or block a real disconnect.
  Future<void> _selectWhileIdle(int index) async {
    _selecting = true;
    try {
      final saved = select(index);
      notifyListeners();
      await saved;
    } finally {
      _selecting = false;
      notifyListeners();
    }
  }

  // Dialogs and queued writes may outlive a subscription refresh. A row can
  // move or receive a new probe/favorite without changing the user’s target.
  int requireCurrentProfile(Profile expected) {
    final index = indexOf(expected);
    final current = index < 0 ? null : profiles[index];
    if (current == null ||
        current.uri != expected.uri ||
        current.providerSuffix != expected.providerSuffix ||
        current.name != expected.name ||
        current.customName != expected.customName) {
      throw const FormatException('Профиль изменился. Выберите заново.');
    }
    return index;
  }

  Future<void> remove(int index) async {
    RangeError.checkValidIndex(index, profiles);
    final target = profiles[index];
    await _mutate(
      () {
        final chosen = profiles[selected];
        profiles.removeAt(requireCurrentProfile(target));
        _keepSelection(chosen);
      },
      validate: () => requireCurrentProfile(target),
      removing: () => [target],
    );
  }

  Future<void> hideSubscriptionProfile(Profile profile) {
    final source = subscriptions
        .where((s) => s.id == profile.subscriptionId)
        .firstOrNull;
    final session = diagnosticSession;
    final initialState = state;
    final chosen = profiles.elementAtOrNull(selected);
    late final int index;
    return _mutate(
      () {
        // Follow equivalent spellings only when this provider has one
        // matching row. Otherwise hide just the literal row the user chose.
        final digest = profile.hiddenProviderDigest;
        final ambiguous = profiles.any(
          (p) =>
              !identical(p, profile) &&
              p.subscriptionId == profile.subscriptionId &&
              p.hiddenProviderDigest == digest,
        );
        subscriptions[index] = source!.copyWith(
          hiddenServers: {
            ...source.hiddenServers,
            if (ambiguous) profile.rawProviderDigest else digest,
          },
        );
        profiles.remove(profile);
        _keepSelection(chosen);
      },
      validate: () {
        index = subscriptions.indexWhere((s) => identical(s, source));
        final current = profiles.elementAtOrNull(selected);
        if (_closing ||
            _disposed ||
            source == null ||
            index < 0 ||
            profile.wireGuard ||
            !profiles.contains(profile) ||
            current == null ||
            current.id != chosen?.id ||
            current.uri != chosen?.uri ||
            session != diagnosticSession ||
            initialState != state) {
          throw const FormatException('Профиль изменился. Выберите заново.');
        }
        if (profileSelectionLocked ||
            connecting ||
            disconnecting ||
            profile.fingerprint == activeProfile ||
            profile.fingerprint == _pendingProfileFingerprint ||
            (running && activeProfile.isEmpty)) {
          throw const FormatException('Сначала отключите VPN.');
        }
        if (source.hiddenServers.length >= maxProfiles) {
          throw const FormatException('Лимит — 500 скрытых серверов подписки.');
        }
      },
    );
  }

  Future<void> resetHiddenServers(Subscription source) {
    late final int index;
    return _mutate(
      () => subscriptions[index] = source.copyWith(hiddenServers: const {}),
      validate: () {
        index = subscriptions.indexWhere((s) => identical(s, source));
        if (_closing || _disposed || index < 0) {
          throw const FormatException('Подписка изменилась. Выберите заново.');
        }
      },
    );
  }

  Future<void> toggleFavorite(int index) async {
    RangeError.checkValidIndex(index, profiles);
    final id = profiles[index].id;
    await _mutate(() {
      final current = _existingProfile(id);
      profiles[current] = profiles[current].copyWith(
        favorite: !profiles[current].favorite,
      );
    });
  }

  Future<void> rename(int index, String name) async {
    RangeError.checkValidIndex(index, profiles);
    final target = profiles[index];
    final clean = _cleanTitle(name);
    late final int current;
    await _mutate(
      () {
        profiles[current] = profiles[current].copyWith(
          name: clean,
          customName: true,
        );
      },
      validate: () => current = requireCurrentProfile(target),
    );
  }

  int requireEditableProfile(Profile expected) {
    final current = requireCurrentProfile(expected);
    if (expected.wireGuard) throw const FormatException(wireGuardSecret);
    if (connecting ||
        disconnecting ||
        expected.fingerprint == _pendingProfileFingerprint ||
        (running &&
            (current == selected || expected.fingerprint == activeProfile))) {
      throw const FormatException(
        'Отключите текущий сервер перед изменением его данных.',
      );
    }
    return current;
  }

  Future<void> edit(int index, String uri, String name) async {
    RangeError.checkValidIndex(index, profiles);
    final old = profiles[index];
    if (old.wireGuard) throw const FormatException(wireGuardSecret);
    final parsed = parseProfile(uri, subscriptionId: old.subscriptionId);
    final clean = _cleanTitle(name);
    late final int current;
    await _mutate(
      () {
        profiles[current] = parsed.copyWith(
          id: old.id,
          name: clean,
          customName: true,
          favorite: profiles[current].favorite,
        );
      },
      validate: () => current = requireEditableProfile(old),
    );
  }

  String exportProfile(int index) {
    RangeError.checkValidIndex(index, profiles);
    final profile = profiles[index];
    if (profile.wireGuard) throw const FormatException(wireGuardSecret);
    final uri = Uri.parse(profile.uri);
    if (isVmessJson(uri)) {
      final data = decodeVmessJson(profile.uri);
      data['ps'] = profile.name;
      return 'vmess://${base64.encode(utf8.encode(jsonEncode(data)))}';
    }
    if (!uri.hasPort && hasProfilePort(profile.uri, uri)) {
      return '${profile.uri.split('#').first}#${Uri.encodeComponent(profile.name)}';
    }
    return uri.replace(fragment: profile.name).toString();
  }

  Future<void> saveExclusions(String value) async {
    if (value.length > 16384) {
      throw const FormatException('Слишком много исключений.');
    }
    await _mutate(() {
      exclusions = value;
    });
  }

  Future<void> pingProfiles([List<int>? indices]) async {
    await _probeBatch([
      for (final i in indices ?? List.generate(profiles.length, (i) => i))
        if (i >= 0 && i < profiles.length) profiles[i],
    ]);
  }

  /// Auto uses only this run's responses. Keep the immutable rows intact so
  /// edits and subscription refreshes invalidate a pending choice.
  Future<Map<Profile, int>> probeAutomatic(
    List<Profile> targets, {
    required bool Function() allowed,
  }) => _probeBatch(targets, autoAllowed: allowed);

  Future<Map<Profile, int>> _probeBatch(
    List<Profile> targets, {
    bool Function()? autoAllowed,
  }) async {
    bool current() => !_closing && (autoAllowed?.call() ?? true);
    if (pinging || !current()) return const {};
    final replies = <Profile, int>{};
    pinging = true;
    notifyListeners();
    var cursor = 0;
    Future<void> worker() async {
      while (cursor < targets.length && current()) {
        final profile = targets[cursor++];
        if (!profiles.contains(profile)) continue;
        int? ms;
        if (!profile.tcpProbeSupported) {
          final index = profiles.indexOf(profile);
          if (autoAllowed == null && index >= 0) {
            profiles[index] = profiles[index].copyWith(clearLatency: true);
          }
          continue;
        }
        try {
          final result = await _request('probe', {'uri': profile.uri});
          final latency = result['latencyMs'];
          if (result['ok'] == true && latency is int && latency >= 0) {
            ms = latency;
          }
        } catch (_) {
          if (!current()) return;
          // Auto needs a reachable daemon to confirm the disconnected state.
          if (autoAllowed != null) continue;
          final watch = Stopwatch()..start();
          try {
            final socket = await Socket.connect(
              profile.server,
              profile.port,
              timeout: const Duration(seconds: 3),
            );
            ms = watch.elapsedMilliseconds;
            socket.destroy();
          } catch (_) {
            ms = null;
          }
        }
        if (!current()) return;
        final index = profiles.indexOf(profile);
        if (autoAllowed != null) {
          if (index >= 0 && ms != null) replies[profile] = ms;
          continue;
        }
        if (index >= 0) {
          profiles[index] = profiles[index].copyWith(
            latencyMs: ms,
            clearLatency: ms == null,
            lastChecked: DateTime.now().toUtc(),
          );
          notifyListeners();
        }
      }
    }

    try {
      await Future.wait(List.generate(min(4, targets.length), (_) => worker()));
      if (autoAllowed == null && !_closing) await _mutate(() {});
      return current() ? replies : const {};
    } finally {
      pinging = false;
      notifyListeners();
    }
  }

  Map<String, String> get routeFeeds =>
      Map<String, String>.from(settings['routeFeeds'] as Map);

  Future<RouteProfile> downloadRouting(Uri url) async {
    if (_closing) throw const FormatException('Приложение закрывается.');
    final http = HttpClient()..connectionTimeout = const Duration(seconds: 8);
    _httpClients.add(http);
    try {
      final source = await fetchRoutingSource(
        http,
        url,
      ).timeout(const Duration(seconds: 15));
      return importRouting(source, android: androidVpn, catalog: routeCatalog);
    } on TimeoutException {
      throw const FormatException('Не удалось загрузить профиль за 15 секунд.');
    } finally {
      _httpClients.remove(http);
      http.close(force: true);
    }
  }

  Future<void> saveSettings(Map<String, dynamic> value) async {
    // Revision changes require the separate, verified catalog flow.
    if (value.containsKey('geoRevision')) {
      throw const FormatException('Выберите версию в разделе «Геобазы».');
    }
    value = {...value};
    // A feed update carries a complete routing snapshot. The user can change
    // it while we validate datasets or wait for an earlier write to finish.
    final feedBase = value.containsKey('routeFeeds') ? settings : null;
    final feed = feedBase == null
        ? null
        : prepareRouteFeedPatch(feedBase, value, android: androidVpn);
    if (feed != null) value = feed.patch;
    final routing =
        value.containsKey('rules') ||
        value.containsKey('routeProfile') ||
        value['routeMode'] == 'rules';
    if (feed?.changedGeo.isNotEmpty == true ||
        (routing && usesDatasets(value['rules'] ?? settings['rules']))) {
      await refreshRouteCatalog();
    }
    await _mutate(() {
      if (feedBase != null && !_sameNetworkSettings(feedBase, settings)) {
        throw const FormatException(
          'Настройки изменились. Повторите действие с актуальным профилем.',
        );
      }
      final validated = _validateSettings({...settings, ...value});
      for (final profile in feed?.changedGeo ?? const <RouteProfile>[]) {
        routeRules(profile.rules, android: androidVpn, catalog: routeCatalog);
      }
      if (routing) {
        // A legacy row can survive edits to another rule, but cannot be
        // introduced anew or silently enabled by a profile/mode change.
        final unchangedProfile =
            validated['routeProfile'] == settings['routeProfile'] &&
            validated['routeMode'] == settings['routeMode'];
        final previous = (settings['rules'] as List).cast<Map>().toList();
        for (final row in (validated['rules'] as List).cast<Map>()) {
          try {
            validateRouteRule(row, android: androidVpn, catalog: routeCatalog);
          } on FormatException {
            if (!unchangedProfile) rethrow;
            final index = previous.indexWhere((old) => mapEquals(old, row));
            if (index < 0) rethrow;
            previous.removeAt(index);
          }
        }
      }
      settings = validated;
    });
  }

  String exportBackup() {
    if (androidVpn && profiles.any((profile) => profile.wireGuard)) {
      throw const FormatException(wireGuardSecret);
    }
    final document = {
      'format': 'velum-backup',
      ..._document(local: false),
      'settings': {...settings}..remove('geoRevision'),
    };
    final pretty = const JsonEncoder.withIndent('  ').convert(document);
    if (utf8.encode(pretty).length <= 4 * maxImportBytes) return pretty;
    // Whitespace can push a valid store past the restore limit. Even the
    // compact backup has an extra format marker compared with profiles.json.
    final compact = jsonEncode(document);
    if (utf8.encode(compact).length > 4 * maxImportBytes) {
      throw const FormatException(
        'Резервная копия больше 4 МБ. Уменьшите число правил или профилей.',
      );
    }
    return compact;
  }

  Future<void> restoreBackup(String source) async {
    if (utf8.encode(source).length > 4 * maxImportBytes) {
      throw const FormatException('Резервная копия больше 4 МБ.');
    }
    final decoded = decodeUniqueJson(
      source,
      invalidMessage: 'Резервная копия содержит повреждённый JSON.',
    );
    if (decoded is! Map || decoded['format'] != 'velum-backup') {
      throw const FormatException('Это не резервная копия Velum.');
    }
    final document = _validatedDocument(decoded, retainLegacy: false);
    for (final profile in document['profiles'] as List<Profile>) {
      if (profile.wireGuard) {
        if (androidVpn) throw const FormatException(wireGuardFileOnly);
        final checked = await _checkedWireGuard(wireGuardConfig(profile.uri));
        if (checked.uri != profile.uri) {
          throw const FormatException(
            'Адрес WireGuard в резервной копии не совпадает с профилем.',
          );
        }
      }
    }
    await _mutate(
      () {
        // The choice belongs to this device. Even a backup without a
        // revision must not silently revert an approved local update.
        final restored = document['settings'] as Map<String, dynamic>;
        // A portable backup cannot authorize a provider's routes or local
        // app identities. Auto-connecting with the restored global exclusions
        // could send traffic directly before the user reviews the new policy.
        restored['autoConnect'] = false;
        restored.remove('geoRevision');
        if (geoRevision.override case final version?) {
          restored['geoRevision'] = version;
        }
        _applyDocument(document);
      },
      allowRecovery: true,
      // Android backups cannot contain WireGuard profiles.
      removing: () => profiles,
      changesSourcePolicy: () =>
          subscriptions.any((s) => s.approvedRouting != null),
      forgetAndroidSource: 'all',
      validate: () {
        final policy = subscriptions.any((s) => s.approvedRouting != null);
        final blocked = androidVpn
            ? !canChangeSourcePolicy || _profileCommandInFlight
            : _pendingSession || (policy && (!canChangeSourcePolicy || busy));
        if (blocked) {
          throw const FormatException('Сначала отключите VPN.');
        }
      },
    );
  }

  Future<void> _prepareDirectory() async {
    await directory.create(recursive: true);
    if (_posixDesktop) {
      final result = await Process.run('chmod', ['700', directory.path]);
      if (result.exitCode != 0) {
        throw const FileSystemException(
          'Не удалось ограничить доступ к каталогу Velum.',
        );
      }
    }
  }

  Future<void> _privateWrite(File target, List<int> bytes) async {
    final handle = await target.open(mode: FileMode.write);
    try {
      if (_posixDesktop) {
        final result = await Process.run('chmod', ['600', target.path]);
        if (result.exitCode != 0) {
          throw const FileSystemException('Не удалось защитить файл Velum.');
        }
      }
      await handle.writeFrom(bytes);
      await handle.flush();
    } finally {
      await handle.close();
    }
  }

  Map<String, dynamic> _document({bool local = true}) => {
    'version': 2,
    'profiles': profiles.map((p) => p.toJson()).toList(),
    'subscriptions': subscriptions.map((s) => s.toJson(local: local)).toList(),
    'selected': selected,
    'exclusions': exclusions,
    'settings': settings,
  };
  Future<bool> _save({
    Map<String, dynamic>? document,
    bool Function()? current,
  }) async {
    // Imported labels are decoded once by their parser. Check the same
    // limits as on restart before replacing the sole working document.
    for (final profile in profiles) {
      _cleanTitle(profile.name);
    }
    await _prepareDirectory();
    final tmp = File('${_file.path}.${Random.secure().nextInt(1 << 32)}.tmp');
    var committed = false;
    try {
      final bytes = utf8.encode(jsonEncode(document ?? _document()));
      if (bytes.length > 4 * maxImportBytes) {
        throw const FormatException(profileFileTooLargeMessage);
      }
      await _privateWrite(tmp, bytes);
      if (current != null && (_closing || !current())) return false;
      await tmp.rename(_file.path);
      committed = true;
      return true;
    } finally {
      // After rename the old path is gone. A failed cleanup probe must
      // never roll memory back behind an already committed deletion.
      if (!committed && await tmp.exists()) {
        await tmp.delete();
      }
    }
  }

  String? _unsavedRoute;
  String routeSaveWarning = '';

  void _afterSave([String? appliedRoute]) {
    _providerGeo.prune();
    if (appliedRoute != null ||
        !running ||
        _unsavedRoute == settings['routeProfile']) {
      routeSaveWarning = '';
      _unsavedRoute = null;
    }
  }

  Future<T> _queueWrite<T>(
    Future<T> Function() action, {
    bool allowRecovery = false,
  }) {
    final result = _writes.then<T>((_) {
      if (_storageError.isNotEmpty && !allowRecovery) {
        throw const FormatException(
          'Исходный файл профилей не загружен. Восстановите проверенную резервную копию перед изменениями.',
        );
      }
      return action();
    });
    _writes = result.then<void>((_) {}, onError: (Object _) {});
    return result;
  }

  Future<void> _mutate(
    void Function() change, {
    bool allowRecovery = false,
    String? appliedRoute,
    Iterable<Profile> Function()? removing,
    void Function()? validate,
    bool Function()? changesSourcePolicy,
    AndroidSourceApps? validateAndroidApps,
    String? forgetAndroidSource,
  }) {
    Future<void> persist() async {
      if (!androidVpn && changesSourcePolicy?.call() == true) {
        await _confirmIdleService();
      }
      // Check queued preconditions before snapshot/rollback. Rejecting a
      // stale preview must not recreate every subscription in the document.
      validate?.call();
      if (validateAndroidApps != null) {
        if (!androidVpn) throw StateError('Android only');
        final response = await _request(
          'validateAppScope',
          validateAndroidApps.toJson(),
        );
        if (response['valid'] != true) {
          throw const FormatException('Обновите список приложений.');
        }
        validate?.call();
      }
      if (androidVpn && forgetAndroidSource != null) {
        // A stopped process can still have an Always-on request. The worker
        // checks its owner and reads back the deletion before acknowledging.
        // A failed disk write can now require manual reconnection but cannot
        // restore a superseded direct exception behind the user's back.
        try {
          final reply = await _request('forgetSource', {
            'source': forgetAndroidSource,
          });
          if (reply['forgotten'] != true) throw const FormatException();
        } catch (_) {
          throw const FormatException(
            'Не удалось обновить данные восстановления VPN. '
            'Отключите VPN и повторите действие.',
          );
        }
        validate?.call();
      }
      // Serialize with edits and wait for confirmation before removing a
      // private profile from either the UI or profiles.json.
      if (androidVpn && removing != null) {
        final targets = [
          for (final p in removing())
            if (p.wireGuard) p.fingerprint,
        ];
        if (targets.isNotEmpty) {
          if (_profileCommandInFlight || targets.contains(activeProfile)) {
            throw const FormatException('Сначала отключите VPN.');
          }
          _forgettingWireGuard = true;
          try {
            final reply = await _request('forgetWireGuard', {
              'fingerprints': targets,
            });
            if (reply['forgotten'] != true) throw const FormatException();
          } catch (_) {
            throw const FormatException(
              'Не удалось очистить данные восстановления. Профиль сохранён.',
            );
          } finally {
            _forgettingWireGuard = false;
          }
        }
      }
      // Capture the live revisions, not a round trip through the storage
      // format. Profiles and subscriptions are immutable and writes replace
      // the settings map. Recreating them on failure invalidates unrelated
      // in-flight reviews and can even discard transient UI state.
      final previous = <String, dynamic>{
        'profiles': profiles.toList(),
        'subscriptions': subscriptions.toList(),
        'selected': selected,
        'exclusions': exclusions,
        'settings': settings,
      };
      var changed = false;
      try {
        change();
        changed = true;
        await _save();
        _afterSave(appliedRoute);
      } catch (_) {
        // A confirmed change of the active network is already effective.
        // On disk failure keep the current rules in memory, so the former
        // profile remains selectable and we can persist the new choice again.
        if (appliedRoute == null || !changed) {
          _applyDocument(previous);
        }
        if (appliedRoute != null) {
          _unsavedRoute = appliedRoute;
          routeSaveWarning =
              'Применён «$appliedRoute». Выбор не сохранён. Проверьте правила перед следующим подключением.';
        }
        rethrow;
      }
      if (allowRecovery && _storageError.isNotEmpty) {
        if (message == _storageError) message = '';
        _storageError = '';
      }
      notifyListeners();
    }

    return _queueWrite(() async {
      if (!androidVpn || forgetAndroidSource == null) return persist();
      if (_pendingProfileFingerprint != null || _selecting || _closing) {
        throw const FormatException('Сначала отключите VPN.');
      }
      _editingAndroidRecovery = true;
      try {
        notifyListeners();
        await persist();
      } finally {
        _editingAndroidRecovery = false;
        if (!_disposed) notifyListeners();
      }
    }, allowRecovery: allowRecovery);
  }

  String _cleanTitle(String value) {
    final clean = value.trim();
    if (clean.isEmpty ||
        clean.length > 200 ||
        clean.contains(RegExp(r'[\r\n\x00]'))) {
      throw const FormatException('Имя: от 1 до 200 символов без переносов.');
    }
    return clean;
  }

  static final _serverDigest = RegExp(r'^[0-9a-f]{64}$');

  Set<String> _readServerHashes(Map<String, dynamic> row, String field) {
    if (!row.containsKey(field)) return const {};
    final keys = row[field];
    if (keys is! List ||
        keys.length > maxProfiles ||
        keys.any((key) => key is! String || !_serverDigest.hasMatch(key))) {
      throw const FormatException('Некорректный список идентификаторов серверов.');
    }
    final result = Set<String>.unmodifiable(keys.cast<String>());
    if (result.length != keys.length) {
      throw const FormatException('Повторный идентификатор сервера.');
    }
    return result;
  }

  DeclinedReply? _readDeclinedReply(Object? raw, Object? error) {
    if (raw case {
      'received': final int received,
      'imported': final int imported,
      'format': final String name,
    }) {
      final change = DeclinedReply.change(error);
      final hidden = raw['hidden'] ?? 0;
      final format = SubscriptionFormat.values
          .where((f) => f.name == name)
          .firstOrNull;
      if (format != null &&
          change != null &&
          change.after == imported &&
          change.before > imported &&
          change.before <= maxProfiles &&
          hidden is int &&
          hidden >= 0 &&
          imported >= 0 &&
          (imported > 0 || hidden > 0) &&
          hidden <= received - imported &&
          received <= maxProfiles) {
        return DeclinedReply(
          received: received,
          imported: imported,
          hidden: hidden,
          format: format,
        );
      }
    }
    return null;
  }

  Map<String, dynamic> _validatedDocument(
    dynamic raw, {
    bool retainLegacy = true,
  }) {
    if (raw is! Map<String, dynamic>) {
      throw const FormatException('Некорректный файл профилей.');
    }
    final version = raw['version'];
    if (version != null && version != 1 && version != 2) {
      throw const FormatException('Версия файла профилей не поддерживается.');
    }
    final rows = raw['profiles'];
    if (rows is! List || rows.length > maxProfiles) {
      throw const FormatException('Некорректный список серверов.');
    }
    final subRows = raw['subscriptions'] ?? [];
    if (subRows is! List || subRows.length > 100) {
      throw const FormatException('Некорректный список подписок.');
    }
    final subs = <Subscription>[];
    final subIds = <String>{};
    for (final row in subRows) {
      if (row is! Map<String, dynamic> ||
          row['id'] is! String ||
          row['url'] is! String ||
          row['title'] is! String) {
        throw const FormatException('Некорректная подписка.');
      }
      final uri = Uri.tryParse(row['url'] as String);
      if (uri == null ||
          uri.scheme != 'https' ||
          uri.host.isEmpty ||
          uri.userInfo.isNotEmpty ||
          !subIds.add(row['id'] as String)) {
        throw const FormatException(
          'Некорректный URL или идентификатор подписки.',
        );
      }
      final minutes = row['intervalMinutes'] ?? 360;
      final ua = row['userAgent'] ?? Subscription.defaultUserAgent;
      if (minutes is! int ||
          minutes < 15 ||
          minutes > 10080 ||
          ua is! String ||
          ua.length > 256 ||
          ua.contains(RegExp(r'[\r\n]')) ||
          (row.containsKey('fullXray') && row['fullXray'] is! bool) ||
          (row.containsKey('originalOnly') && row['originalOnly'] is! bool) ||
          (row['fullXray'] == true && row['originalOnly'] == true) ||
          (row.containsKey('unsupportedRouting') && row['unsupportedRouting'] is! bool) ||
          (row['unsupportedRouting'] == true && row['suggestedRouting'] != null) ||
          (row['autoUpdate'] != null && row['autoUpdate'] is! bool)) {
        throw const FormatException('Некорректные параметры подписки.');
      }
      int? number(String key) {
        final v = row[key];
        if (v != null && (v is! int || v < 0)) {
          throw const FormatException('Некорректная статистика подписки.');
        }
        return v as int?;
      }

      DateTime? date(String key) {
        final v = row[key];
        if (v == null) {
          return null;
        }
        if (v is! String || DateTime.tryParse(v) == null) {
          throw const FormatException('Некорректная дата.');
        }
        return DateTime.parse(v);
      }

      // The service rejects shadowed scopes. Flutter must do so before
      // turning an unrecognised key into an apparent lack of restrictions.
      if (retainLegacy) {
        final scope = androidVpn ? 'androidAppScope' : 'sourceApps';
        final lower = scope.toLowerCase();
        if (row.keys.any((k) => k != scope && k.toLowerCase() == lower)) {
          throw const FormatException(
            'Проверьте выбор приложений для подписки.',
          );
        }
      }
      // Portable imports never grant consent to a direct route.
      final approved = retainLegacy
          ? storedSubscriptionRouting(row['approvedRouting'])
          : null;
      final apps = approved != null && !androidVpn
          ? SourceAppPolicy.fromJson(
              row['sourceApps'],
              windows: usesWindowsService,
            )
          : const SourceAppPolicy.provider();
      if (approved != null) effectiveSourceRouting(approved, apps);
      var androidApps = const AndroidSourceApps.inherit();
      if (retainLegacy && androidVpn && row.containsKey('androidAppScope')) {
        if (approved == null) {
          throw const FormatException('Нет правил для выбора приложений.');
        }
        androidApps = AndroidSourceApps.fromJson(row['androidAppScope']);
      }
      subs.add(
        Subscription(
          id: row['id'] as String,
          url: row['url'] as String,
          title: _cleanTitle(row['title'] as String),
          userAgent: ua,
          fullXray: row['fullXray'] == true,
          originalOnly: row['originalOnly'] == true,
          hiddenServers: _readServerHashes(row, 'hiddenServers'),
          autoTransports: _readServerHashes(row, 'autoTransports'),
          autoTitle: safeAutoTitle(row['autoTitle']),
          suggestedRouting: storedSubscriptionRouting(row['suggestedRouting']),
          approvedRouting: approved,
          sourceApps: apps,
          androidApps: androidApps,
          unsupportedRouting: row['unsupportedRouting'] == true,
          autoUpdate: row['autoUpdate'] as bool? ?? false,
          intervalMinutes: minutes,
          lastUpdated: date('lastUpdated'),
          upload: number('upload'),
          download: number('download'),
          total: number('total'),
          expires: date('expires'),
          importFormat: SubscriptionFormat.values
              .where((f) => f.name == row['importFormat'])
              .firstOrNull,
          importSummary:
              row['importSummary'] is String &&
                  RegExp(
                    r'^Импортировано \d{1,3} из \d{1,3}\. Пропущено дублей \d{1,3}\.(?: Скрыто \d{1,3}\.)?$',
                  ).hasMatch(row['importSummary'] as String)
              ? row['importSummary'] as String
              : '',
          announceText: row['announceText'] is String
              ? (row['announceText'] as String).substring(
                  0,
                  (row['announceText'] as String).length.clamp(0, 4096),
                )
              : null,
          error: row['error'] is String ? row['error'] as String : '',
          declinedReply: _readDeclinedReply(row['declinedReply'], row['error']),
          supportUrl: row['supportUrl'] is String
              ? _safeWebUrl(row['supportUrl'] as String)
              : null,
          webpageUrl: row['webpageUrl'] is String
              ? _safeWebUrl(row['webpageUrl'] as String)
              : null,
        ),
      );
    }
    final parsed = <Profile>[];
    final ids = <String>{};
    final legacyDuplicates = <int>[];
    for (final row in rows) {
      if (row is! Map<String, dynamic> || row['uri'] is! String) {
        throw const FormatException('Некорректный сервер в файле.');
      }
      final subId = row['subscriptionId'];
      if (subId != null && (subId is! String || !subIds.contains(subId))) {
        throw const FormatException(
          'Сервер ссылается на неизвестную подписку.',
        );
      }
      final raw = row['uri'] as String;
      var profile =
          (!androidVpn || version == 2) &&
              subId == null &&
              raw.startsWith('wireguard://')
          ? storedWireGuard(raw)
          : parseProfile(
              raw,
              subscriptionId: subId as String?,
              retainLegacy: retainLegacy,
            );
      final id = row['id'] is String && (row['id'] as String).isNotEmpty
          ? row['id'] as String
          : profile.id;
      if (id.length > 100) {
        throw const FormatException('Некорректный идентификатор сервера.');
      }
      if (!ids.add(id)) {
        if (version == 2) {
          throw const FormatException('Повторный идентификатор сервера.');
        }
        legacyDuplicates.add(parsed.length);
      }
      final name = row['name'];
      if (name != null && name is! String) {
        throw const FormatException('Некорректное имя сервера.');
      }
      final suffix = row['providerSuffix'];
      if (suffix != null) {
        final endpoint = raw.split('#').first;
        if (subId == null ||
            suffix is! String ||
            (suffix.isNotEmpty && !suffix.startsWith('#')) ||
            endpoint.length + suffix.length > 16384 ||
            suffix.contains(RegExp(r'[\r\n\u0085\u2028\u2029]')) ||
            Uri.tryParse('$endpoint$suffix') == null) {
          throw const FormatException('Некорректная метка сервера подписки.');
        }
      }
      final favorite = row['favorite'];
      final latency = row['latencyMs'];
      final checked = row['lastChecked'];
      if ((favorite != null && favorite is! bool) ||
          (latency != null && (latency is! int || latency < 0)) ||
          (checked != null &&
              (checked is! String || DateTime.tryParse(checked) == null)) ||
          (row['customName'] != null && row['customName'] is! bool)) {
        throw const FormatException('Некорректные свойства сервера.');
      }
      profile = profile.copyWith(
        id: id,
        name: name == null ? profile.name : _cleanTitle(name as String),
        favorite: favorite as bool? ?? false,
        latencyMs: latency as int?,
        lastChecked: checked == null ? null : DateTime.parse(checked as String),
        customName: row['customName'] as bool? ?? false,
        providerSuffix: suffix as String?,
      );
      parsed.add(profile);
    }
    // Reserve all original IDs before assigning replacements to v1 duplicates.
    for (final index in legacyDuplicates) {
      final profile = parsed[index];
      var id = '${profile.id}-legacy-$index';
      var attempt = 0;
      while (id.length > 100 || !ids.add(id)) {
        id = 'legacy-$index-${attempt++}';
      }
      parsed[index] = profile.copyWith(id: id);
    }
    var selectedIndex = raw['selected'] ?? 0;
    if (version != 2 &&
        selectedIndex is int &&
        (selectedIndex < 0 || selectedIndex >= max(1, parsed.length))) {
      selectedIndex = 0;
    }
    final exclusionsValue = raw['exclusions'] ?? '';
    if (selectedIndex is! int ||
        selectedIndex < 0 ||
        selectedIndex >= max(1, parsed.length) ||
        exclusionsValue is! String ||
        exclusionsValue.length > 16384) {
      throw const FormatException('Некорректный выбор сервера или исключения.');
    }
    final config = raw['settings'] ?? <String, dynamic>{};
    if (config is! Map<String, dynamic>) {
      throw const FormatException('Некорректные настройки.');
    }
    return {
      'profiles': parsed,
      'subscriptions': subs,
      'selected': selectedIndex,
      'exclusions': exclusionsValue,
      'settings': _validateSettings({
        ...defaultSettings,
        ...config,
      }, retainLegacy: retainLegacy),
      'migrated': version != 2,
    };
  }

  void _applyDocument(Map<String, dynamic> document) {
    profiles
      ..clear()
      ..addAll(document['profiles'] as List<Profile>);
    subscriptions
      ..clear()
      ..addAll(document['subscriptions'] as List<Subscription>);
    selected = document['selected'] as int;
    exclusions = document['exclusions'] as String;
    settings = document['settings'] as Map<String, dynamic>;
  }

  Map<String, dynamic> _validateSettings(
    Map<String, dynamic> value, {
    bool retainLegacy = true,
  }) {
    if (GeoRevision.read(value) == GeoRevision.standard) {
      value.remove('geoRevision');
    }
    if (value.keys.any(
      (k) => k != 'geoRevision' && !defaultSettings.containsKey(k),
    )) {
      throw const FormatException('Неизвестный параметр настроек.');
    }
    for (final key in [
      'geoAutoUpdate',
      'ipv6',
      'fragment',
      'reconnect',
      'autoConnect',
      'autostart',
      'minimizeToTray',
      'systemProxy',
    ]) {
      if (value[key] is! bool) {
        throw const FormatException('Некорректный переключатель настройки.');
      }
    }
    if (!['system', 'light', 'dark'].contains(value['theme']) ||
        !['proxy', 'tun'].contains(value['mode']) ||
        !['global', 'rules'].contains(value['routeMode'])) {
      throw const FormatException('Некорректный режим настроек.');
    }
    if (![
          'velum-acid-violet',
          'hyper-amethyst',
          'cyber-orchid',
          'acid-matrix',
          'incy-emerald',
        ].contains(value['themeId']) ||
        ![
          'topography',
          'hex-grid',
          'cyber-circuit',
          'dot-constellation',
          'aurora-clean',
          'rings',
          'diamonds',
          'triangles',
          'crosses',
          'orbital',
          'silk',
          'prism',
          'starmap',
          'bloom',
          'interference',
        ].contains(value['patternId']) ||
        value['patternIntensity'] is! int ||
        (value['patternIntensity'] as int) < 0 ||
        (value['patternIntensity'] as int) > 100 ||
        !['compact', 'wide'].contains(value['desktopLayout']) ||
        !['ru', 'en'].contains(value['language'])) {
      throw const FormatException('Некорректные параметры оформления.');
    }
    final mtu = value['mtu'];
    final port = value['proxyPort'];
    if (mtu is! int ||
        mtu < 1280 ||
        mtu > 9000 ||
        port is! int ||
        port < 1024 ||
        port > 65535) {
      throw const FormatException('MTU: 1280–9000; порт: 1024–65535.');
    }
    for (final key in ['dns', 'directDns', 'interface']) {
      if (value[key] is! String ||
          (value[key] as String).length > 2048 ||
          (value[key] as String).contains(RegExp(r'[\r\n\x00]'))) {
        throw const FormatException('Некорректные сетевые настройки.');
      }
    }
    final profiles = RoutingProfiles.read(
      value,
      android: androidVpn,
      retainLegacy: retainLegacy,
    );
    value.addAll(profiles.patch());
    value['routeFeeds'] = validateRouteFeeds(value['routeFeeds'], profiles);
    if (androidVpn) value.addAll(_androidSettings);
    return jsonDecode(jsonEncode(value)) as Map<String, dynamic>;
  }

  Future<Map<String, dynamic>> _request(
    String path, [
    Map<String, dynamic>? body,
  ]) async {
    if (_closing && path != 'disconnect' && path != 'status') {
      throw StateError('Velum client is closing');
    }
    final requestRevision = _daemonRevision;
    final importRevision = path == 'geodata/import'
        ? (_catalogRevision, diagnosticSession)
        : null;
    if (daemonRequest != null) return daemonRequest!(path, body);
    if (_token.isEmpty) {
      _token = (await _tokenFile.readAsString()).trim();
    }
    if (_closing && path != 'disconnect' && path != 'status') {
      throw StateError('Velum client is closing');
    }
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 2)
      ..findProxy = (_) => 'DIRECT';
    _httpClients.add(client);
    try {
      final request = await client
          .openUrl(body == null ? 'GET' : 'POST', apiBase.resolve(path))
          .timeout(const Duration(seconds: 3));
      if (importRevision != null &&
          importRevision != (_catalogRevision, diagnosticSession)) {
        throw StateError('Stale inventory');
      }
      request.followRedirects = false;
      request.headers.set('Authorization', 'Bearer $_token');
      if (body != null) {
        request.headers.contentType = ContentType.json;
        request.write(jsonEncode(body));
      }
      final response = await request.close().timeout(
        const Duration(seconds: 25),
      );
      if (response.statusCode == 401) {
        throw const FormatException('Токен службы не совпадает.');
      }
      if (importRevision != null && response.statusCode != HttpStatus.ok) {
        throw const FormatException('Служба не подтвердила установку.');
      }
      // Guard errors must never be applied as a daemon connection status.
      if ((path == 'guard' || path.startsWith('guard/')) &&
          response.statusCode != HttpStatus.ok) {
        throw const FormatException('Диагностика фильтра недоступна.');
      }
      final bytes = <int>[];
      await for (final chunk in response.timeout(const Duration(seconds: 4))) {
        bytes.addAll(chunk);
        if (bytes.length > maxImportBytes) {
          throw const FormatException('Ответ службы слишком большой.');
        }
      }
      if (path == 'wireguard') {
        return decodeWireGuardReply(response.statusCode, bytes);
      }
      final data = jsonDecode(utf8.decode(bytes));
      if (data is! Map<String, dynamic>) {
        throw const FormatException('Некорректный ответ службы.');
      }
      if (response.statusCode >= 400) {
        if (data['state'] is String && requestRevision == _daemonRevision) {
          _apply(data);
        }
        if (path == 'connect' &&
            body?['requireWindowsTunOwnerVersion'] == 2 &&
            !_supportsWindowsTunOwner(data) &&
            data['state'] is String) {
          throw const FormatException(windowsTunOwnerNotice);
        }
        if (path == 'connect' &&
            body?['requireLinuxTunUdpLease'] == true &&
            data['state'] is String) {
          final notice = _linuxTunProcessNotice(data);
          if (notice != null) throw FormatException(notice);
        }
        throw FormatException(
          data['error'] is String
              ? data['error'] as String
              : 'Ошибка службы ${response.statusCode}.',
        );
      }
      return data;
    } finally {
      _httpClients.remove(client);
      client.close(force: true);
    }
  }

  Future<void> refresh() {
    if (_closing || busy || _polling || _consoleChanging) {
      return Future<void>.value();
    }
    final work = _refresh();
    _refreshTasks.add(work);
    return work.whenComplete(() => _refreshTasks.remove(work));
  }

  Future<void> _refresh() async {
    _polling = true;
    try {
      await _readStatus();
    } finally {
      _polling = false;
      notifyListeners();
    }
    await proxyIdle;
  }

  Future<void> _readStatus() async {
    final revision = _daemonRevision;
    try {
      final data = await _request('status');
      if (!_closing && revision == _daemonRevision) {
        _apply(data);
        if (activeProfileMismatch) await _restoreActiveProfile();
      }
    } catch (_) {
      if (!_closing && revision == _daemonRevision) _markOffline();
    }
  }

  // The service can outlive the UI or a subscription update.
  Future<void> _restoreActiveProfile() async {
    final index = profiles.indexWhere(_matchesActive);
    if (index < 0) return;
    try {
      await select(index);
    } catch (_) {
      if ((running || connecting) &&
          index < profiles.length &&
          _matchesActive(profiles[index])) {
        selected = index;
        message = 'Не удалось сохранить выбор активного сервера.';
      }
    }
  }

  void _markOffline() => _apply({...status, 'state': 'offline'});

  void _clearDesktopCheck() {
    _desktopCheckExpiry?.cancel();
    _desktopCheckExpiry = null;
    if (verified || status['latencyMs'] != null) {
      status = {...status, 'verified': false, 'latencyMs': null};
    }
  }

  void _apply(
    Map<String, dynamic> data, {
    Profile? accepted,
    bool checkedHere = false,
  }) {
    if (_closing) return;
    _daemonRevision++;
    // Keep diagnostics across ordinary polls. Count every transition so a
    // return to the same profile cannot revive a previous session's snapshot.
    // Android reports elapsed time but no connectedAt.
    final oldUptime = status['uptimeSeconds'];
    final newUptime = data['uptimeSeconds'];
    final sessionChanged =
        state != data['state'] ||
        mode != (data['mode'] ?? '') ||
        status['activeProfile'] != data['activeProfile'] ||
        status['activeSource'] != data['activeSource'] ||
        status['activeRuleDigest'] != data['activeRuleDigest'] ||
        status['connectionPending'] != data['connectionPending'] ||
        status['connectedAt'] != data['connectedAt'] ||
        status['serviceMode'] != data['serviceMode'] ||
        (oldUptime is int && newUptime is int && newUptime < oldUptime);
    if (sessionChanged) _routeRevision++;
    final previousDelay = status['latencyMs'];
    if (data['state'] == 'offline' ||
        status['serviceMode'] != data['serviceMode']) {
      _forgetCatalog();
    }
    // A poll can land immediately after a rejected permission dialog or
    // profile switch. Keep that feedback only while the same session lasts.
    if (androidVpn &&
        (state != data['state'] ||
            activeProfile != (data['activeProfile'] ?? '') ||
            status['activeSource'] != data['activeSource'] ||
            (data['error'] as String? ?? '').isNotEmpty ||
            message != _androidActionError)) {
      _androidActionError = '';
    }
    status = data;
    state = data['state'] as String? ?? 'offline';
    if (!androidVpn) {
      // Status has no measurement timestamp. A poll (even on GUI startup)
      // can revoke a local check, but cannot establish or renew one.
      final delay = data['latencyMs'];
      if (!running || !verified || delay is! int || delay < 0) {
        _clearDesktopCheck();
      } else if (checkedHere) {
        _desktopCheckExpiry = Timer(const Duration(minutes: 1), () {
          _clearDesktopCheck();
          notifyListeners();
        });
      } else if (_desktopCheckExpiry == null ||
          sessionChanged ||
          previousDelay != delay) {
        _clearDesktopCheck();
      }
    }
    _trackSessionOwner(accepted);
    mode = data['mode'] as String? ?? '';
    message = _storageError.isNotEmpty
        ? _storageError
        : _proxyError.isNotEmpty
        ? _proxyError
        : _androidActionError.isNotEmpty
        ? _androidActionError
        : data['error'] as String? ?? '';
    _queueProxy();
    _resumeImportedGeo();
  }

  int get _localProxyPort {
    final endpoint = Uri.tryParse('http://${status['proxy'] ?? ''}');
    if (endpoint != null && endpoint.hasPort && endpoint.port > 0) {
      return endpoint.port;
    }
    return settings['proxyPort'] as int? ?? 2080;
  }

  Future<void> _queueProxy({bool retry = false}) {
    final revision = ++_proxyRevision;
    if (retry) _lastProxyAttempt = null;
    // Both reads of journal status and OS writes share this queue. Each item
    // evaluates current intent, not the state captured by an old HTTP reply.
    _proxyWork = _proxyWork.then((_) => _reconcileProxy(revision));
    return _proxyWork;
  }

  Future<void> _reconcileProxy(int revision) async {
    if (revision != _proxyRevision) return;
    final manager = proxyManager;
    if (manager == null) return;
    try {
      if (!manager.isSupported) {
        systemProxyStatus = SystemProxyStatus.unsupported;
        return;
      }
      final port = _localProxyPort;
      final wants =
          !_closing &&
          _vpnRequested != false &&
          (_pendingProxyPreference ?? settings['systemProxy'] == true) &&
          mode != 'tun';
      final uncertain =
          state == 'offline' ||
          state == 'connecting' ||
          state == 'reconnecting';
      // An explicit disable/shutdown needs no listener evidence. Only ambiguous
      // daemon availability requires probing before changing an owned proxy.
      final listening = wants && (state == 'running' || uncertain)
          ? await isProxyInboundListening(port)
          : false;
      if (revision != _proxyRevision) return;
      final intent = wants && listening && state == 'running'
          ? 'enable'
          : wants && listening && uncertain
          ? 'preserve'
          : 'restore';
      final key = '$intent:$port:$state:$mode';
      if (_lastProxyAttempt != key) {
        _lastProxyAttempt = key;
        if (_recoveryPending) {
          _recoveryPending = false;
          await manager.recoverIfOrphaned(
            host: '127.0.0.1',
            port: port,
            isVpnRunning: listening && (state == 'running' || uncertain),
            isProxyInboundActive: listening,
            userWantsProxy: wants,
          );
          if (revision != _proxyRevision) {
            // Recovery may have finished without applying the requested state.
            if (_lastProxyAttempt == key) _lastProxyAttempt = null;
            return;
          }
        }
        if (intent == 'enable') {
          await manager.enable(host: '127.0.0.1', port: port);
        } else if (intent == 'restore') {
          await manager.restore(host: '127.0.0.1', port: port);
        }
        if (revision != _proxyRevision) return;
        if (intent != 'preserve') {
          if (message == _proxyError) message = '';
          _proxyError = '';
        }
      }
      final actual = await manager.getStatus('127.0.0.1', port);
      if (revision != _proxyRevision) return;
      systemProxyStatus = actual;
    } catch (error) {
      if (revision != _proxyRevision) return;
      _proxyError = 'Не удалось согласовать системный прокси: $error';
      message = _proxyError;
      systemProxyStatus = error is SystemProxyConflictException
          ? SystemProxyStatus.conflict
          : SystemProxyStatus.error;
    } finally {
      if (revision == _proxyRevision) notifyListeners();
    }
  }

  Future<void> refreshSystemProxyStatus() => _queueProxy();

  Future<void> setSystemProxyEnabled(bool enabled) async {
    if (_closing) return;
    final revision = ++_preferenceRevision;
    _pendingProxyPreference = enabled;
    try {
      await saveSettings({'systemProxy': enabled});
    } catch (_) {
      if (revision == _preferenceRevision) {
        _pendingProxyPreference = null;
        await _queueProxy(retry: true);
      }
      rethrow;
    }
    if (revision == _preferenceRevision) {
      _pendingProxyPreference = null;
      await _queueProxy(retry: true);
    }
    await proxyIdle;
  }

  /// Probes whether a local TCP listener is actively accepting connections on the proxy port.
  Future<bool> isProxyInboundListening([int? port]) async {
    final targetPort = port ?? (settings['proxyPort'] as int? ?? 2080);
    if (proxyListenerProbe != null) return proxyListenerProbe!(targetPort);
    try {
      final socket = await Socket.connect(
        '127.0.0.1',
        targetPort,
        timeout: const Duration(milliseconds: 300),
      );
      socket.destroy();
      return true;
    } catch (_) {
      return false;
    }
  }

  bool get supportsGuardJournal => Platform.isLinux && !androidVpn;

  // The separate filter can outlive a VPN connection.
  (int, int) get diagnosticSession => (_connectionRevision, _routeRevision);

  // A probe never updates connection status or grants an internet check.
  // Native code chooses the active endpoint. No URI crosses this channel.
  Future<int?> pingActiveAndroidEndpoint() async {
    if (!androidVpn || !running || busy || activeProfile.isEmpty ||
        activeProfileMismatch || _closing || _disposed) {
      return null;
    }
    final session = diagnosticSession;
    final fingerprint = activeProfile;
    try {
      final reply = await _request('endpointPing').timeout(const Duration(seconds: 4));
      final ms = reply['latencyMs'];
      if (session == diagnosticSession && fingerprint == activeProfile &&
          running && !busy && !activeProfileMismatch && !_closing && !_disposed &&
          reply.length == 1 && ms is int && ms >= 1 && ms <= 2500) {
        return ms;
      }
    } on UnsupportedError {
      rethrow;
    } catch (_) {
      // A missed probe or stale session does not imply a failed VPN.
    }
    return null;
  }

  bool get supportsKillSwitch =>
      supportsGuardJournal &&
      _linuxDesktop &&
      status['linuxKillSwitchVersion'] is int &&
      status['linuxKillSwitchVersion'] == 1 &&
      state != 'offline';

  bool get _guardIdle =>
      supportsKillSwitch &&
      !linuxServiceReadOnly &&
      !_consoleChanging &&
      state == 'disconnected';

  bool get canChangeGuard => _guardIdle && !_serviceChanging;

  bool get canPlanGuard =>
      tunAllowed &&
      settings['mode'] == 'tun' &&
      profiles.elementAtOrNull(selected)?.uri.isNotEmpty == true;

  Future<GuardJournal> guardJournal() async => (await readGuard()).state;

  Future<GuardReading> readGuard() async {
    if (!supportsGuardJournal) return unknownGuard;
    final session = diagnosticSession;
    try {
      final data = await _request('guard');
      if (session != diagnosticSession) return unknownGuard;
      final managed = data['managed'] == true;
      final generation = data['generation'];
      if (managed && !validGuardGeneration(generation)) return unknownGuard;
      if (data.length == (managed ? 3 : 1)) {
        for (final value in GuardJournal.values) {
          if (value.name == data['state'] &&
              (!managed || (value != GuardJournal.absent &&
                  value != GuardJournal.unconfirmed))) {
            return (
              state: value,
              managed: managed,
              generation: generation as String?,
            );
          }
        }
      }
    } catch (_) {
      // Older daemons may not support this endpoint. Never expose raw errors.
    }
    return unknownGuard;
  }

  /// Keep profile credentials on the authenticated API. The helper receives
  /// only the exact numeric endpoint and full URI digest the user approved.
  Future<GuardResult?> changeGuard(
    GuardAction action,
    GuardReading before, {
    required bool Function() current,
    required Future<bool> Function(LinuxGuardPlan?) confirm,
  }) async {
    final session = diagnosticSession;
    final enable = action == GuardAction.enable;
    final uri = profiles.elementAtOrNull(selected)?.uri;
    final uplink = settings['interface'] as String? ?? '';
    bool valid({bool dispatch = false}) =>
        current() &&
        session == diagnosticSession &&
        _guardIdle &&
        _serviceChanging == dispatch &&
        switch (action) {
          GuardAction.enable =>
            before.state == GuardJournal.absent &&
                canPlanGuard &&
                profiles.elementAtOrNull(selected)?.uri == uri &&
                (settings['interface'] ?? '') == uplink,
          GuardAction.disable =>
            before.managed && validGuardGeneration(before.generation),
          GuardAction.recover => before.state == GuardJournal.unconfirmed,
        };
    const stale = FormatException(
      'Проверьте службу, подключение и выбранный профиль. Обновите данные.',
    );
    if (!valid()) throw stale;
    LinuxGuardPlan? plan;
    if (enable) {
      try {
        plan = LinuxGuardPlan.parse(
          await _request('guard/plan', {
            'uri': uri,
            'settings': {'mode': 'tun', if (uplink.isNotEmpty) 'interface': uplink},
          }),
          profile: crypto.sha256.convert(utf8.encode(uri!)).toString(),
          requestedInterface: uplink,
        );
      } catch (_) {
        throw const FormatException(
          'Не удалось определить адрес сервера и интерфейс. Проверьте профиль TUN и доступ к сети.',
        );
      }
    }
    if (!valid()) throw stale;
    if (action == GuardAction.disable &&
        (await readGuard() != before || !valid())) {
      throw stale;
    }
    if (!await confirm(plan)) return null;
    if (!valid()) throw stale;
    await _readStatus();
    if (!valid() || await readGuard() != before || !valid()) throw stale;
    // Serialize the entire authorization prompt with service and tray actions.
    GuardReceipt? receipt;
    GuardAuthorizationFailure? authorization;
    await _changeLinuxService(() async {
      try {
        receipt = await _linuxServiceController.changeGuard(
          action,
          plan: plan,
          generation: before.generation,
          current: () => valid(dispatch: true),
        );
      } on GuardAuthorizationFailure catch (failure) {
        authorization = failure;
      } catch (_) {
        // A failed helper may have committed. Always re-read before retrying.
      }
    });
    final after = await readGuard();
    final filter = await verifyGuardReading(after);
    final confirmed = receipt != null && session == diagnosticSession &&
        switch (action) {
          GuardAction.enable =>
            after.managed &&
                after.generation == receipt?.generation &&
                filter == GuardFilter.match,
          GuardAction.disable => after.state == GuardJournal.absent,
          GuardAction.recover =>
            after.state == GuardJournal.absent || filter == GuardFilter.match,
        };
    // If the journal advanced during the prompt, the fresh reading takes
    // precedence over any hint from the old authorization attempt.
    final stable = session == diagnosticSession &&
        before == after &&
        (after.state == GuardJournal.absent || filter == GuardFilter.match);
    return (
      reading: after,
      filter: filter,
      confirmed: confirmed,
      authorization: stable ? authorization : null,
    );
  }

  // /verify reports only the journal state. A replacement can have the
  // same state, so bracket the comparison with the managed record identity.
  Future<GuardFilter> verifyGuardReading(GuardReading reading) async {
    final session = diagnosticSession;
    final result = await verifyGuard(reading.state);
    if (reading.managed &&
        (await readGuard() != reading || session != diagnosticSession)) {
      return GuardFilter.journalChanged;
    }
    return result;
  }

  Future<GuardFilter> verifyGuard(GuardJournal journal) async {
    if (!supportsGuardJournal ||
        journal == GuardJournal.absent ||
        journal == GuardJournal.unconfirmed) {
      return GuardFilter.unconfirmed;
    }
    final session = diagnosticSession;
    try {
      final data = await _request('guard/verify');
      if (session != diagnosticSession || data.length != 2) {
        return GuardFilter.unconfirmed;
      }
      if (!GuardJournal.values.any((value) => value.name == data['state']) ||
          data['filter'] is! String) {
        return GuardFilter.unconfirmed;
      }
      // A busy daemon cannot report the journal state.
      if (data['state'] == 'unconfirmed' && data['filter'] == 'unavailable') {
        return GuardFilter.unavailable;
      }
      if (data['state'] != journal.name) {
        return GuardFilter.journalChanged;
      }
      return switch (data['filter']) {
        'match' => GuardFilter.match,
        'mismatch' => GuardFilter.mismatch,
        'unavailable' => GuardFilter.unavailable,
        _ => GuardFilter.unconfirmed,
      };
    } catch (_) {
      // The daemon may support the journal but not verification.
      return GuardFilter.unavailable;
    }
  }

  /// Shared by pending requests and snapshots already visible in the dialog.
  (int, int)? get liveRouteSession => running && !disconnecting && !_closing
      ? diagnosticSession
      : null;

  Future<List<Map<String, dynamic>>> liveRoutes() async {
    final session = liveRouteSession;
    if (session == null) {
      throw const FormatException('Активное подключение недоступно.');
    }
    final response = await _request('routes');
    final entries = response['entries'];
    if (session != liveRouteSession || entries is! List) {
      throw const FormatException('Устаревший ответ службы.');
    }
    return entries.cast<Map<String, dynamic>>();
  }

  Future<void> refreshLogs() async {
    final result = await _request('logs');
    if (_closing) return;
    final entries = result['entries'];
    if (entries is List) {
      logs
        ..clear()
        ..addAll(entries.whereType<Map<String, dynamic>>().take(500));
      notifyListeners();
    }
  }

  void clearLocalLogs() {
    logs.clear();
    notifyListeners();
  }

  Future<void> checkConnection() async => _runCommand(() async {
    if (androidVpn) {
      _apply(await _request('check', {}));
      return;
    }
    final revision = ++_daemonRevision;
    _clearDesktopCheck();
    notifyListeners();
    final reply = await _request('check', {});
    if (revision == _daemonRevision) _apply(reply, checkedHere: true);
  });
  Future<void> reconnect() {
    if (_closing || profiles.isEmpty) return Future<void>.value();
    return _connectionCommand(true);
  }

  Future<void> disconnect() {
    if (_closing) return Future<void>.value();
    return _connectionCommand(false);
  }

  // Replace through the same command queue as a server switch. Services
  // validate their candidate before stopping the old core. A polling response
  // for the previous session must never commit a pending routing choice.
  Future<bool> switchRoutingProfile(String name) async {
    if (_closing ||
        busy ||
        !running ||
        profiles.isEmpty ||
        activeProfile.isEmpty ||
        activeProfileMismatch ||
        _storageError.isNotEmpty) {
      throw const FormatException(
        'Проверьте активный сервер и состояние службы.',
      );
    }
    if (usingSubscriptionRouting) {
      throw const FormatException(
        'У этого сервера собственные правила. Отключите VPN и выберите общую маршрутизацию в подписке.',
      );
    }
    if (mode != settings['mode']) {
      throw const FormatException(
        'Режим службы отличается от настроек. Сначала проверьте режим подключения.',
      );
    }
    final current = RoutingProfiles.read(settings, android: androidVpn);
    final target = current.others.where((p) => p.name == name).firstOrNull;
    if (target == null) {
      throw const FormatException('Профиль больше недоступен.');
    }
    final policy = current.select(target).patch();
    await _connectionCommand(true, policy: policy);
    return !_closing &&
        (running || _androidRouteRetry) &&
        settings['routeProfile'] == name &&
        routeSaveWarning.isEmpty;
  }

  // Android's connectReply only succeeds after persisting the new request.
  // The uplink can disappear between that commit and delivery of the reply.
  bool get _androidRouteRetry =>
      androidVpn &&
      state == 'reconnecting' &&
      mode == 'tun' &&
      status['serviceMode'] == 'android' &&
      (status['error'] == '' || status['requestCommitted'] == true) &&
      status['scopeInvalid'] != true;

  Future<void> _connectionCommand(
    bool connect, {
    Profile? candidate,
    Map<String, dynamic>? policy,
  }) {
    final original = settings;
    final snapshot = activeProfile;
    final originalExclusions = exclusions;
    if (_consoleChanging ||
        _serviceChanging ||
        (androidVpn && (busy || (connect && _editingAndroidRecovery)))) {
      return _connectionWork;
    }
    _cancelCurrentCheck();
    final revision = ++_connectionRevision;
    _daemonRevision++;
    _vpnRequested = connect;
    _pendingProfileFingerprint =
        candidate?.fingerprint ??
        (androidVpn && connect
            ? profiles.elementAtOrNull(selected)?.fingerprint
            : null);
    _queueProxy(retry: true);
    _connectionWork = _connectionWork.then((_) async {
      if (_closing || revision != _connectionRevision) return;
      await _runCommand(() async {
        final target = connect
            ? candidate ?? profiles.elementAtOrNull(selected)
            : null;
        if (connect && target == null) {
          throw const FormatException('Выберите сервер.');
        }
        final source = _subscription(target?.subscriptionId);
        final approved = source?.approvedRouting;
        final apps = source?.sourceApps ?? const SourceAppPolicy.provider();
        final androidApps = source?.androidApps ?? const AndroidSourceApps.inherit();
        if (androidApps.custom &&
            (!androidVpn || approved == null || target?.wireGuard != false)) {
          throw const FormatException('Проверьте выбор приложений подписки.');
        }
        final customApps = apps.mode != SourceAppMode.provider;
        if (customApps) {
          if (approved == null) {
            throw const FormatException('Проверьте правила подписки.');
          }
          // Windows may have upgraded since the previous poll. Check its
          // capabilities against the fresh status below, even on a retry.
          if (!_windowsDesktop) _requireSourceAppSupport(apps);
        }
        final provider = approved == null
            ? null
            : androidVpn
            ? androidApps.effective(approved)
            : effectiveSourceRouting(approved, apps);
        if (provider != null &&
            !(customApps && _windowsDesktop) &&
            !supportsSubscriptionRouting) {
          throw const FormatException(
            'Для этих правил подписки обновите службу Velum. Общие правила не применены.',
          );
        }
        if (provider != null && policy != null) {
          throw const FormatException('Проверьте правила подписки.');
        }
        final network = provider != null
            ? {...settings, 'routeMode': provider.mode, 'rules': provider.rules}
            : policy == null
            ? settings
            : _validateSettings({...original, ...policy});
        if (connect &&
            network['routeMode'] == 'rules' &&
            usesDatasets(network['rules'])) {
          await refreshRouteCatalog();
          if (_closing || revision != _connectionRevision) return;
          // A route edit may revoke a direct rule while the inventory is
          // pending. Profile switches and provider overrides are checked below.
          if (policy == null &&
              provider == null &&
              !_sameNetworkSettings(network, settings)) {
            throw const FormatException(
              'Настройки изменились. Повторите подключение.',
            );
          }
        }
        final rules = connect && network['routeMode'] == 'rules'
            ? routeRules(
                network['rules'],
                android: androidVpn,
                catalog: routeCatalog,
              )
            : const <RouteRule>[];
        final requireTunProcesses =
            (_linuxDesktop || _windowsDesktop) &&
            network['mode'] == 'tun' &&
            rules.any((rule) => rule['type'] == 'process');
        if ((policy != null || customApps || requireTunProcesses) &&
            !androidVpn) {
          // The desktop service can outlive the GUI. A matching server URI
          // alone doesn't distinguish a system tunnel from a local proxy.
          final status = await _request('status');
          if (_closing || revision != _connectionRevision) return;
          _apply(status);
          if (requireTunProcesses) {
            final notice = tunProcessUpdateNotice;
            if (notice != null) throw FormatException(notice);
            if (!_sameNetworkSettings(original, settings)) {
              throw const FormatException(
                'Настройки изменились. Повторите подключение.',
              );
            }
          }
          if (customApps) _requireSourceAppSupport(apps);
        }
        if (policy != null &&
            (!running ||
                mode != network['mode'] ||
                snapshot != activeProfile ||
                activeProfileMismatch ||
                !identical(settings, original) ||
                exclusions != originalExclusions)) {
          throw const FormatException(
            'Соединение или настройки изменились. Выберите профиль ещё раз.',
          );
        }
        if (target != null &&
            (supportsSubscriptionRouting ||
                provider != null ||
                requireTunProcesses)) {
          // A catalog read can overlap provider replacement or deletion.
          // Never send a different profile under an earlier policy snapshot.
          if (indexOf(target) < 0 ||
              profiles[indexOf(target)].uri != target.uri ||
              (candidate == null && indexOf(target) != selected) ||
              _subscription(target.subscriptionId)?.approvedRouting !=
                  approved ||
              _subscription(target.subscriptionId)?.sourceApps !=
                  source?.sourceApps ||
              _subscription(target.subscriptionId)?.androidApps !=
                  source?.androidApps ||
              (customApps && !_sameNetworkSettings(original, settings)) ||
              (provider != null &&
                  (geoRevision != GeoRevision.read(network) ||
                      !supportsSubscriptionRouting))) {
            throw const FormatException(
              'Сервер или правила изменились. Повторите подключение.',
            );
          }
          _pendingProfileFingerprint = target.fingerprint;
        }
        final requireSource =
            !androidVpn && supportsSubscriptionRouting && target != null;
        final data = await _request(
          connect ? 'connect' : 'disconnect',
          connect
              ? _connectBody(
                  target!,
                  network,
                  rules: rules,
                  providerRules: provider != null,
                  androidApps: androidApps,
                  requireProcessRouteGuard: apps.mode == SourceAppMode.only,
                  requireLinuxTunUdpLease: requireTunProcesses && _linuxDesktop,
                  requireWindowsTunOwner:
                      requireTunProcesses && _windowsDesktop,
                )
              : {},
        );
        if (revision != _connectionRevision) return;
        if (requireTunProcesses &&
            _windowsDesktop &&
            !_supportsWindowsTunOwner(data)) {
          throw const FormatException(windowsTunOwnerNotice);
        }
        if (_windowsDesktop &&
            apps.mode == SourceAppMode.only &&
            data['processRouteGuard'] != true) {
          throw const FormatException(_processGuardNotice);
        }
        if (requireTunProcesses && _linuxDesktop) {
          final notice = _linuxTunProcessNotice(data);
          if (notice != null) throw FormatException(notice);
        }
        // A request can start while the replacement command is in flight.
        _routeRevision++;
        _apply(
          data,
          // A retry can still belong to the previous request. Its URI
          // alone cannot resolve a shared endpoint to the new provider.
          accepted:
              data['state'] != 'reconnecting' &&
                  (data['error'] as String? ?? '').isEmpty
              ? target
              : null,
        );
        if (target != null &&
            (requireSource &&
                    running &&
                    (data['activeSource'] !=
                            _sourceMarker(target.subscriptionId) ||
                        !_matchesActive(target)) ||
                androidVpn &&
                    (running || _androidRouteRetry) &&
                    activeProfile.isNotEmpty &&
                    !_matchesActive(target))) {
          throw const FormatException('Служба не подтвердила смену сервера.');
        }
        if (policy != null) {
          if (_closing ||
              (!running && !_androidRouteRetry) ||
              activeProfile != snapshot ||
              mode != network['mode'] ||
              (!_androidRouteRetry && (data['error'] as String? ?? '').isNotEmpty)) {
            throw const FormatException(
              'Служба не подтвердила смену маршрутизации.',
            );
          }
          try {
            await _mutate(() {
              // The user can change appearance while the service starts.
              // Never overwrite a concurrent edit to routing or transport.
              if (!_sameNetworkSettings(original, settings) ||
                  exclusions != originalExclusions) {
                throw const FormatException(
                  'Настройки изменились во время переподключения.',
                );
              }
              settings = _validateSettings({...settings, ...policy});
            }, appliedRoute: network['routeProfile'] as String);
          } catch (_) {
            throw const FormatException(
              'Правила применены, но не сохранены. Перед следующим подключением проверьте профиль.',
            );
          }
        }
        // Android may lose its uplink after persisting the replacement.
        // Save the confirmed choice before a disconnect can erase that proof.
        if (candidate != null &&
            (running ||
                (_androidRouteRetry &&
                    _matchesActive(candidate) &&
                    (candidate.wireGuard || data['activeSource'] != null)))) {
          final index = indexOf(candidate);
          if (index < 0) {
            throw const FormatException(
              'Подключённый профиль удалён из списка.',
            );
          }
          try {
            await select(index);
          } on FileSystemException {
            final currentIndex = indexOf(candidate);
            if (currentIndex >= 0) selected = currentIndex;
            throw const FormatException(
              'Сервер переключён. Не удалось сохранить выбор профиля.',
            );
          }
        }
      });
      if (revision == _connectionRevision) _pendingProfileFingerprint = null;
    });
    return _connectionWork;
  }

  static bool _sameNetworkSettings(
    Map<String, dynamic> before,
    Map<String, dynamic> after,
  ) {
    if (identical(before, after)) return true;
    const keys = {
      ..._networkKeys,
      'geoRevision',
      'routeProfile',
      'routeProfiles',
      'routeFeeds',
    };
    // Validation normalizes nested rules to a stable, JSON-compatible shape.
    return keys.every(
      (key) => jsonEncode(before[key]) == jsonEncode(after[key]),
    );
  }

  Map<String, dynamic> _connectBody(
    Profile profile,
    Map<String, dynamic> network, {
    required List<RouteRule> rules,
    required bool providerRules,
    required bool requireLinuxTunUdpLease,
    AndroidSourceApps androidApps = const AndroidSourceApps.inherit(),
    bool requireWindowsTunOwner = false,
    bool requireProcessRouteGuard = false,
  }) {
    final direct = (providerRules ? '' : exclusions)
        .split(RegExp(r'[,\n]'))
        .map((v) => v.trim())
        .where((v) => v.isNotEmpty)
        .toList();
    if (androidVpn && profile.wireGuard) {
      if (_forgettingWireGuard || !profiles.any((p) => p.uri == profile.uri)) {
        throw const FormatException('Профиль удаляется или уже удалён.');
      }
      if (network['ipv6'] != true) {
        throw const FormatException(
          'Для WireGuard включите IPv6 в настройках VPN.',
        );
      }
      if (direct.isNotEmpty ||
          rules.any((rule) => rule['action'] == 'direct')) {
        throw const FormatException(
          'Для WireGuard уберите исключения и правила «Напрямую».',
        );
      }
    }
    return {
      'uri': profile.uri,
      // The service answering /connect may have restarted after /status.
      // Older strict decoders reject the version field even after a stale
      // successful status check.
      if (requireLinuxTunUdpLease) ...{
        'requireLinuxTunUdpLease': true,
        'requireLinuxTunUdpLeaseVersion': 2,
      },
      if (requireWindowsTunOwner) 'requireWindowsTunOwnerVersion': 2,
      if (requireProcessRouteGuard) 'requireProcessRouteGuard': true,
      if (supportsSubscriptionRouting && (!androidVpn || !profile.wireGuard))
        'profileSource': _sourceMarker(profile.subscriptionId),
      if (androidVpn && androidApps.custom)
        'androidAppScope': androidApps.toJson(),
      'exclusions': direct,
      'settings': {
        for (final key in _networkKeys) key: network[key],
        'geoRevision': ?GeoRevision.read(network).override,
        if (requireLinuxTunUdpLease ||
            requireWindowsTunOwner ||
            network['routeMode'] == 'global')
          'rules': rules,
      },
    };
  }

  Future<void> toggle() {
    // A second click may arrive before the disabled button is rendered.
    // Explicit disconnect() still supersedes an in-flight desktop command.
    if (busy) return _connectionWork;
    if (androidVpn && state == 'offline') return refresh();
    if (_selecting && !running && !connecting) return Future<void>.value();
    if (androidVpn && disconnecting) return _connectionWork;
    // A rejected command is not evidence that the tunnel is active. Only
    // fall back to the last intent when the daemon's state is unknown.
    final active =
        running ||
        connecting ||
        pendingDesktopConnection ||
        (!androidVpn && state == 'offline' && _vpnRequested == true);
    return active ? disconnect() : reconnect();
  }

  bool get usesWindowsService => Platform.isWindows;

  Future<void> installWindowsService() async {
    await runWindowsServiceInstaller();
    await verifyWindowsService();
  }

  /// A successful installer exit only confirms SCM startup. The GUI user
  /// may not be the identity that granted elevation and received token access.
  Future<void> verifyWindowsService() async {
    if (_closing) throw StateError('Velum client is closing');
    _token = '';
    _forgetCatalog();
    // Ignore any poll started with the previous token. A periodic refresh()
    // can skip a busy poll, so always request fresh authenticated status here.
    _daemonRevision++;
    _routeRevision++;
    await _readStatus();
    notifyListeners();
    if (_closing || state == 'offline') {
      throw const WindowsServiceUnavailable(
        'Установка завершена, но приложение не может связаться со службой. '
        'Проверьте, запущена ли служба Velum. Если в UAC выбрана другая '
        'учётная запись, у текущего пользователя может не быть доступа к токену.',
      );
    }
    if (status['serviceMode'] != 'windows-service' || !tunAllowed) {
      throw const WindowsServiceUnavailable(
        'Установка завершена, но служба Windows с поддержкой TUN недоступна. '
        'Проверьте, какой процесс Velum запущен.',
      );
    }
  }

  @protected
  Future<void> runWindowsServiceInstaller() async {
    if (!Platform.isWindows) {
      throw const FormatException(
        'Системная служба доступна только в Windows.',
      );
    }
    final executable = File(
      '${File(Platform.resolvedExecutable).parent.path}\\bin\\velumd.exe',
    );
    if (!await executable.exists()) {
      throw const FormatException(
        'Не найден bin\\velumd.exe рядом с приложением Velum.',
      );
    }
    final script = windowsServiceInstallScript(executable.path);
    final encoded = base64Encode(_utf16le(script));
    final result = await Process.run('powershell', [
      '-NoProfile',
      '-NonInteractive',
      '-ExecutionPolicy',
      'Bypass',
      '-EncodedCommand',
      encoded,
    ]);
    if (result.exitCode != 0) {
      throw windowsServiceInstallError(result.exitCode);
    }
  }

  Future<void> _ensureClientToken() async {
    final file = _tokenFile;
    if (await file.exists()) {
      try {
        final content = (await file.readAsString()).trim();
        if (content.length >= 32) {
          _token = content;
          return;
        }
      } catch (_) {}
    }
    final random = Random.secure();
    final bytes = List<int>.generate(32, (_) => random.nextInt(256));
    final tokenHex = bytes
        .map((b) => b.toRadixString(16).padLeft(2, '0'))
        .join();
    try {
      await _prepareDirectory();
      await _privateWrite(file, utf8.encode('$tokenHex\n'));
      _token = tokenHex;
    } catch (_) {}
  }

  @protected
  Future<bool> hasLinuxSystemd() => Directory('/run/systemd/system').exists();

  bool get ownsLinuxConsole => _linuxConsole?.active == true;

  // An offline service can still be protecting a connection. Never start a
  // fallback on its behalf, on another API address, or for a TUN profile.
  bool get canStartLinuxConsole =>
      _linuxDesktop &&
      (_statusTimerStarted || daemonRequest != null) &&
      !_serviceChanging &&
      !ownsLinuxConsole &&
      !_closing &&
      !_disposed &&
      !_consoleChanging &&
      !_selecting &&
      !protectionMayBeActive &&
      state == 'offline' &&
      !managedByService &&
      settings['mode'] == 'proxy' &&
      apiBase.toString() == 'http://127.0.0.1:27841/v1/' &&
      (daemonRequest == null || _linuxConsole != null);

  bool get canStopLinuxConsole =>
      _linuxDesktop &&
      ownsLinuxConsole &&
      !_closing &&
      !_disposed &&
      !_consoleChanging &&
      !_selecting &&
      ((_linuxConsole!.stopping && !busy) ||
          (!protectionMayBeActive &&
              serviceMode == 'console' &&
              (state == 'disconnected' || state == 'error')));

  Future<void> changeLinuxConsole({required bool start}) {
    if (_consoleChanging) return _connectionWork;
    if (!(start ? canStartLinuxConsole : canStopLinuxConsole)) {
      return Future<void>.value();
    }
    final retryStop = !start && _linuxConsole!.stopping;
    _consoleChanging = true;
    final revision = ++_connectionRevision;
    _daemonRevision++;
    _connectionWork = _connectionWork.then((_) async {
      try {
        if (_closing || revision != _connectionRevision) return;
        await _runCommand(() async {
          if (start) {
            if (state != 'offline' ||
                settings['mode'] != 'proxy' ||
                managedByService) {
              return;
            }
            await _startBundledConsole();
          } else if (retryStop) {
            // The listener may be gone or already belong to another daemon.
            await _linuxConsole!.stop();
          } else {
            final current = await _request('status');
            if (_closing) return;
            _apply(current);
            if (current['serviceMode'] != 'console' ||
                current['tunAllowed'] != false ||
                current['connectionPending'] != false ||
                !_consoleStopped(current)) {
              throw const FormatException('Сначала отключите соединение.');
            }
            await _linuxConsole!.stop();
            if (!_closing) _markOffline();
          }
        });
      } finally {
        _consoleChanging = false;
        notifyListeners();
      }
    });
    notifyListeners();
    return _connectionWork;
  }

  Future<void> _startBundledConsole() async {
    if (_token.isEmpty && daemonRequest == null) {
      throw const FormatException(
        'Не удалось подготовить доступ к локальному процессу. Проверьте права на папку Velum.',
      );
    }
    final console = _linuxConsole ??= LinuxConsole();
    await console.start(tokenFile: _tokenFile.absolute.path);
    try {
      if (_closing) {
        await console.stop();
        return;
      }
      final current = await _request('status');
      if (_closing) {
        await console.stop();
        return;
      }
      if (!console.active ||
          current['serviceMode'] != 'console' ||
          current['tunAllowed'] != false ||
          current['state'] != 'disconnected' ||
          current['connectionPending'] != false) {
        throw const FormatException('Не удалось подтвердить локальный режим.');
      }
      _apply(current);
    } catch (_) {
      await console.stop();
      throw const FormatException(
        'Локальный режим не подтверждён. Проверьте, не запущена ли другая служба Velum.',
      );
    }
  }

  Future<void> _changeLinuxService(Future<void> Function() action) async {
    if (_consoleChanging || ownsLinuxConsole) {
      throw const FormatException(
        'Остановите локальный режим на главном экране перед запуском службы.',
      );
    }
    if (_serviceChanging) {
      throw const FormatException('Подождите завершения операции со службой.');
    }
    if (linuxServiceReadOnly) {
      throw const FormatException(
        'Завершите текущую операцию, отключите VPN и системный прокси Velum.',
      );
    }
    _serviceChanging = true;
    notifyListeners();
    try {
      await action();
    } finally {
      _serviceChanging = false;
      notifyListeners();
    }
  }

  Future<LinuxServiceState> checkLinuxServiceState() async {
    if (!Platform.isLinux) return LinuxServiceState.notInstalled;
    try {
      if (!await hasLinuxSystemd()) {
        return LinuxServiceState.checkError;
      }
      final unitFile = File('/etc/systemd/system/velum.service');
      final hasUnit = await unitFile.exists();
      if (!hasUnit) {
        final listResult = await Process.run('systemctl', [
          'list-unit-files',
          'velum.service',
        ]);
        if (listResult.exitCode != 0 ||
            !listResult.stdout.toString().contains('velum.service')) {
          return LinuxServiceState.notInstalled;
        }
      }

      final activeResult = await Process.run('systemctl', [
        'is-active',
        'velum.service',
      ]);
      final activeText = activeResult.stdout.toString().trim();
      if (activeText == 'active') {
        if (state != 'offline' && tunAllowed) {
          return LinuxServiceState.running;
        } else {
          return LinuxServiceState.unavailable;
        }
      } else {
        return LinuxServiceState.installedStopped;
      }
    } catch (_) {
      return LinuxServiceState.checkError;
    }
  }

  Future<void> startLinuxService({bool restart = false}) =>
      _changeLinuxService(() => _startLinuxService(restart));

  Future<void> _startLinuxService(bool restart) async {
    if (!Platform.isLinux) {
      throw const FormatException('Действие доступно только на Linux.');
    }
    if (!await hasLinuxSystemd()) {
      throw const FormatException(
        'В системе не обнаружен активный systemd. Служба Velum требует systemd.',
      );
    }

    final action = restart ? 'restart' : 'start';
    _forgetCatalog();
    _routeRevision++;
    final result = await _linuxServiceController.control(action);
    if (result.exitCode != 0) {
      final stderr = result.stderr.toString().trim();
      if (result.exitCode == 126 ||
          stderr.contains('dismissed') ||
          stderr.contains('canceled') ||
          stderr.contains('cancelled')) {
        throw const FormatException('Авторизация отменена пользователем.');
      }
      if (stderr.contains('No authentication agent found')) {
        throw FormatException(
          'В графической сессии не найден Polkit Authentication Agent. '
          'Выполните в терминале sudo systemctl $action velum.service',
        );
      }
      final operation = restart ? 'перезапустить' : 'запустить';
      final detail = stderr.isEmpty ? 'код ${result.exitCode}' : stderr;
      throw FormatException('Не удалось $operation службу ($detail).');
    }

    final deadline = DateTime.now().add(const Duration(seconds: 10));
    while (DateTime.now().isBefore(deadline)) {
      await refresh();
      if (state != 'offline' && tunAllowed) {
        return;
      }
      await Future<void>.delayed(const Duration(milliseconds: 250));
    }

    throw const FormatException(
      'Служба запущена, но API не ответило вовремя. Проверьте: journalctl -u velum.service',
    );
  }

  Future<void> stopLinuxService() => _changeLinuxService(_stopLinuxService);

  Future<void> _stopLinuxService() async {
    if (!Platform.isLinux) {
      throw const FormatException('Действие доступно только на Linux.');
    }
    final result = await _linuxServiceController.control('stop');
    if (result.exitCode != 0) {
      final stderr = result.stderr.toString().trim();
      if (result.exitCode == 126 || stderr.contains('dismissed')) {
        throw const FormatException('Авторизация отменена пользователем.');
      }
      throw FormatException('Ошибка остановки службы: $stderr');
    }

    await refresh();
  }

  Future<void> uninstallLinuxService() =>
      _changeLinuxService(_uninstallLinuxService);

  Future<void> _uninstallLinuxService() async {
    if (!Platform.isLinux) {
      throw const FormatException('Действие доступно только на Linux.');
    }
    final result = await _linuxServiceController.control('uninstall');
    if (result.exitCode != 0) {
      final stderr = result.stderr.toString().trim();
      if (result.exitCode == 126 || stderr.contains('dismissed')) {
        throw const FormatException('Авторизация отменена пользователем.');
      }
      throw FormatException('Ошибка удаления службы: $stderr');
    }

    await refresh();
  }

  Future<void> installLinuxService() =>
      _changeLinuxService(_installLinuxService);

  Future<void> _installLinuxService() async {
    if (!Platform.isLinux) {
      throw const FormatException('Действие доступно только на Linux.');
    }
    if (!await hasLinuxSystemd()) {
      throw const FormatException(
        'В системе не обнаружен активный systemd. Служба Velum требует systemd.',
      );
    }
    await _ensureClientToken();

    final result = await _linuxServiceController.install(
      tokenFile: _tokenFile.absolute.path,
    );
    if (result.exitCode != 0) {
      final stderr = result.stderr.toString().trim();
      if (result.exitCode == 126 || stderr.contains('dismissed')) {
        throw const FormatException('Авторизация отменена пользователем.');
      }
      throw FormatException('Ошибка установки службы: $stderr');
    }
    await refresh();
  }

  List<int> _utf16le(String value) {
    final bytes = <int>[];
    for (final unit in value.codeUnits) {
      bytes
        ..add(unit & 0xff)
        ..add((unit >> 8) & 0xff);
    }
    return bytes;
  }

  Future<void> _runCommand(Future<void> Function() action) async {
    if (_closing || busy) {
      return;
    }
    busy = true;
    _androidActionError = '';
    message = '';
    notifyListeners();
    try {
      await action();
    } on FormatException catch (error) {
      // Only a post-command snapshot can confirm whether Android kept the
      // previous tunnel. A poll started before the command is already stale.
      if (androidVpn && !_closing) await _readStatus();
      if (!_closing) {
        if (androidVpn) _androidActionError = error.message;
        message = error.message;
      }
    } catch (_) {
      if (!_closing) {
        _markOffline();
        message = androidVpn
            ? 'Служба VPN недоступна. Повторите попытку.'
            : 'Служба недоступна. Проверьте её запуск и токен.';
      }
    } finally {
      busy = false;
      notifyListeners();
    }
  }

  bool get protectionMayBeActive =>
      running ||
      busy ||
      _pendingSession ||
      _vpnRequested == true ||
      state == 'connecting' ||
      state == 'reconnecting' ||
      systemProxyStatus == SystemProxyStatus.enabled;

  /// Freeze work using the existing proxy queue; keep the daemon alive until
  /// the user has resolved cleanup errors and explicitly committed to exit.
  Future<void> prepareForExit({bool retry = false}) async {
    _exitSnapshot ??= _ExitSnapshot(_vpnRequested, protectionMayBeActive);
    await shutdown();
    if (retry) await _queueProxy(retry: true);
    await _verifyExitProxy();
  }

  Future<void> _verifyExitProxy() async {
    if (_proxyError.isNotEmpty) throw FormatException(_proxyError);
    if (proxyManager != null && await proxyManager!.backupFile.exists()) {
      throw const FormatException(
        'Восстановление системного прокси не подтверждено. Журнал сохранён.',
      );
    }
  }

  Future<void> cancelExit() async {
    if (_disposed) return;
    final snapshot = _exitSnapshot;
    if (snapshot == null) return;
    await _shutdownFuture;
    _closing = false;
    _shutdownFuture = null;
    _vpnRequested = snapshot.vpnRequested;
    _exitSnapshot = null;
    _exitConsole = null;
    _exitDaemonFinished = false;
    _lastProxyAttempt = null;
    if (_initialization != null) _startTimers();
    await refresh();
    if (snapshot.protectionExpected &&
        (!running ||
            (mode != 'tun' &&
                settings['systemProxy'] == true &&
                systemProxyStatus != SystemProxyStatus.enabled))) {
      message = _proxyError.isNotEmpty ? _proxyError : 'Выход отменён. Защита соединения не подтверждена; проверьте подключение.';
      notifyListeners();
    }
  }

  // A stopped transport can still have a scheduled console reconnect.
  bool _consoleStopped(Map<String, dynamic> response) =>
      const ['disconnected', 'error'].contains(response['state']) &&
      response['connectionPending'] != true;

  Future<void> finishExit({bool force = false}) async {
    if (!force) await _verifyExitProxy();
    if (_exitDaemonFinished) return;
    // Keep an idle owned process alive through a cancelled exit as well.
    // Closing its private input ends only this process, even if a service
    // has since replaced it on the public loopback port.
    if (_rememberExitConsole() != null) {
      await _stopExitConsole(force: force);
      return;
    }
    if (!(_exitSnapshot?.protectionExpected ?? false) || managedByService) {
      _exitDaemonFinished = true;
      return;
    }
    try {
      final latest = await _request('status');
      final owner = latest['serviceMode'];
      if (owner == 'systemd' || owner == 'windows-service') {
        _exitDaemonFinished = true;
        return;
      }
      if (!_consoleStopped(latest)) {
        if (owner != 'console') {
          throw const FormatException(
            'Не удалось определить владельца сетевого демона.',
          );
        }
        final stopped = await _request('disconnect', {});
        if (!_consoleStopped(stopped)) {
          throw const FormatException(
            'Локальный демон не подтвердил отключение.',
          );
        }
      }
      _exitDaemonFinished = true;
    } catch (error) {
      if (!force) {
        throw FormatException(
          'Не удалось завершить локальное соединение: $error',
        );
      }
      _exitDaemonFinished = true;
    }
  }

  // Pin the owner before draining work. An exit notification can arrive
  // during cleanup or between a stop timeout and the user's retry.
  LinuxConsole? _rememberExitConsole() {
    final console = _linuxConsole;
    if (console != null && (console.active || console.exitFailed)) {
      _exitConsole ??= console;
    }
    return _exitConsole;
  }

  Future<void> _stopExitConsole({required bool force}) async {
    if (_exitDaemonFinished) return;
    final console = _exitConsole!;
    try {
      if (console.active || console.exitFailed) await console.stop();
    } on FormatException {
      if (!force) rethrow;
    } catch (_) {
      if (!force) {
        throw const FormatException(
          'Локальный процесс Velum не подтвердил завершение.',
        );
      }
    }
    _exitDaemonFinished = true;
  }

  /// Orderly GUI exit awaits pending writes and restores only owned settings.
  Future<void> shutdown({bool disconnectConsole = false}) {
    final local = _rememberExitConsole() != null;
    final work = _shutdownFuture ??= _shutdown(disconnectConsole && !local);
    if (!disconnectConsole || !local) return work;
    return work.then((_) => _stopExitConsole(force: false));
  }

  Future<void> _shutdown(bool disconnectConsole) async {
    _cancelCurrentCheck();
    _closing = true;
    _forgetCatalog();
    final stopConsole =
        disconnectConsole &&
        !managedByService &&
        (running || _pendingSession || _vpnRequested == true);
    _vpnRequested = false;
    _connectionRevision++;
    _daemonRevision++;
    _timer?.cancel();
    _desktopCheckExpiry?.cancel();
    _subscriptionTimer?.cancel();
    for (final client in _httpClients.toList()) {
      client.close(force: true);
    }
    // Cleanup joins the same queue immediately, behind any in-flight apply.
    _queueProxy(retry: true);
    await _initialization;
    await _connectionWork;
    await Future.wait(_refreshTasks.toList());
    await _autoUpdateWork;
    if (stopConsole) {
      try {
        await _request('disconnect', {});
      } catch (_) {}
    }
    // Initialization may have still been constructing the manager at exit.
    await _queueProxy();
    await proxyIdle;
    await _writes;
  }

  @override
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    unawaited(_disposeClient());
    super.dispose();
  }

  Future<void> _disposeClient() async {
    await shutdown();
    if (ownsLinuxConsole && !_exitDaemonFinished) {
      // Flutter can tear down a view without invoking the window controller.
      // Its async disposal has no dialog. Normal exit reports stop errors.
      try {
        await _linuxConsole!.stop();
      } catch (_) {}
    }
  }
}

class _StaleAutomaticChoice implements Exception {
  const _StaleAutomaticChoice();
}
