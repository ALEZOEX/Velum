import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:flutter/foundation.dart';

import 'client.dart';

typedef MobileTcpConnect = Future<ConnectionTask<Socket>> Function(
  String host,
  int port,
);
typedef _Address = (String, int);
typedef _ProfileKey = (String, String?, String);

_ProfileKey _key(Profile p) => (p.id, p.subscriptionId, p.uri);

class MobileTcpMeasurement {
  const MobileTcpMeasurement(this.milliseconds);

  // Null indicates a failed attempt. Missing history has no measurement.
  final int? milliseconds;

  String get compact => switch (milliseconds) {
    null => 'н/д',
    0 => '<1 мс',
    final ms => '$ms мс',
  };

  String get label =>
      milliseconds == null ? 'TCP · нет соединения' : 'TCP · $compact';
  String get lastLabel => 'Последний замер $label';
}

// Order by dial completion, even if a different page finishes its batch first.
class _Sample extends MobileTcpMeasurement {
  _Sample(super.milliseconds);

  static int _next = 0;
  final int order = _next++;
}

/// Android has no daemon probe endpoint. Only the server address and port
/// reach the dialer. Never send the profile URI, credentials or test payloads.
class MobileProbes extends ChangeNotifier {
  MobileProbes(this.client, {MobileTcpConnect? connect})
    : _connect = connect ?? Socket.startConnect {
    client.addListener(_clientChanged);
    _clientChanged();
  }

  final VelumClient client;
  final MobileTcpConnect _connect;
  // Keep the last measurement across tab switches, only in this app session.
  static final _history = Expando<Map<_Address, _Sample>>();
  late final _results = _history[client] ??= <_Address, _Sample>{};
  final _batch = <_Address, _Sample>{};
  // Only successful profiles from the last completed batch on this page
  // can be suggested. Session history is for sorting and labels only.
  final _latest = <_ProfileKey, int>{};
  static final _addresses = Expando<_Address>();
  Map<_Address, _Sample>? _previous;
  final _pending = <_Address>{};
  final _active = <_Dial, _Address>{};
  Map<_ProfileKey, _Address>? _run;
  List<WeakReference<Profile>>? _validated;
  int total = 0;
  int get completed => total - _pending.length;
  bool get running => _run != null;
  bool get allowed =>
      client.androidVpn &&
      !client.profileSelectionLocked &&
      (client.state == 'disconnected' || client.state == 'error');

  // Profile is immutable. Avoid decoding every VMess JSON again on each
  // progress frame, even when sorting a full subscription.
  static _Address? _address(Profile p) {
    if (_addresses[p] case final cached?) return cached;
    if (!p.tcpProbeSupported) return null;
    // VMess JSON preserves DNS case. Keep IPv6 zone identifiers intact.
    final host = p.server;
    return _addresses[p] = (
      host.contains(':') ? host : host.toLowerCase(),
      p.port,
    );
  }

  Set<_Address> _targets(Iterable<Profile> profiles) =>
      profiles.map(_address).nonNulls.toSet();

  int count(Iterable<Profile> profiles) => _targets(profiles).length;

  /// Ignore display history, including measurements from a cancelled batch.
  int? latestMs(Profile profile) =>
      allowed && !running ? _latest[_key(profile)] : null;

  Profile? best(Iterable<Profile> visible) {
    if (!allowed || running || _latest.isEmpty) return null;
    final selected = client.profiles.elementAtOrNull(client.selected);
    Profile? best;
    int? fastest;
    for (final profile in visible) {
      final ms = _latest[_key(profile)];
      if (ms == null) continue;
      // Keep the current choice on ties, otherwise use the displayed order.
      if (fastest == null ||
          ms < fastest ||
          ms == fastest && profile == selected) {
        best = profile;
        fastest = ms;
      }
    }
    return best;
  }

  // Keep the displayed status and the retry filter consistent with this
  // page's batch, falling back to history for untouched addresses.
  _Sample? _display(_Address? address) => _batch[address] ?? _results[address];

  ({int total, int answered, int failed}) summary(Iterable<Profile> profiles) {
    final targets = _targets(profiles);
    var answered = 0;
    var failed = 0;
    for (final address in targets) {
      if (_pending.contains(address)) continue;
      final sample = _display(address);
      if (sample == null) continue;
      if (sample.milliseconds == null) {
        failed++;
      } else {
        answered++;
      }
    }
    return (total: targets.length, answered: answered, failed: failed);
  }

  bool failed(Profile profile) {
    final address = _address(profile);
    if (address == null || _pending.contains(address)) return false;
    final sample = _display(address);
    return sample != null && sample.milliseconds == null;
  }

  String? label(Profile profile) {
    final address = _address(profile);
    if (address == null) return 'UDP · TCP не проверяется';
    if (_pending.contains(address)) {
      return _active.containsValue(address) ? 'Проверка TCP…' : 'В очереди TCP';
    }
    return _display(address)?.label;
  }

  // Read only the session history. Opening the picker must never dial a server.
  static String? lastLabel(VelumClient client, Profile profile) {
    final address = _address(profile);
    if (address == null) return 'UDP · TCP не проверяется';
    return lastMeasurement(client, profile)?.lastLabel;
  }

  static MobileTcpMeasurement? lastMeasurement(
    VelumClient client,
    Profile profile,
  ) {
    final results = _history[client];
    if (results == null || results.isEmpty) return null;
    return results[_address(profile)];
  }

  void sort(List<Profile> profiles) {
    // Keep the list still under the user's finger until the batch finishes.
    final previous = _previous;
    _sort(
      profiles,
      previous == null ? _display : (address) => previous[address],
    );
  }

  static bool hasMeasurement(VelumClient client, Iterable<Profile> profiles) {
    final results = _history[client];
    return results != null &&
        profiles.any((p) => results[_address(p)]?.milliseconds != null);
  }

  static void sortByHistory(VelumClient client, List<Profile> profiles) {
    final results = _history[client];
    if (results != null) _sort(profiles, (address) => results[address]);
  }

  static void _sort(List<Profile> profiles, _Sample? Function(_Address?) read) {
    // Keep aliases with identical names in subscription order. Dart's
    // List.sort need not preserve equal elements in a long list.
    final keys = {
      for (final (index, p) in profiles.indexed)
        p: (
          time: read(_address(p))?.milliseconds ?? 1 << 30,
          name: p.name.toLowerCase(),
          index: index,
        ),
    };
    profiles.sort((a, b) {
      final left = keys[a]!;
      final right = keys[b]!;
      final order = left.time.compareTo(right.time);
      if (order != 0) return order;
      final name = left.name.compareTo(right.name);
      return name != 0 ? name : left.index.compareTo(right.index);
    });
  }

  // The client mutates its list in place. Compare immutable rows by identity
  // without retaining removed profiles or rebuilding sets on status updates.
  bool _unchanged(List<Profile> rows) {
    final validated = _validated;
    if (validated == null || validated.length != rows.length) return false;
    for (var i = 0; i < rows.length; i++) {
      if (!identical(validated[i].target, rows[i])) return false;
    }
    return true;
  }

  void _clientChanged() {
    // Another listener may already have pruned the shared history.
    // Recommendations belong to this page and still need validation.
    if (!running && _results.isEmpty && _batch.isEmpty) return;
    final rows = client.profiles;
    if (_unchanged(rows)) {
      if (!allowed) cancel();
      return;
    }
    _validated = rows.map(WeakReference<Profile>.new).toList(growable: false);
    final current = _targets(rows);
    _results.removeWhere((address, _) => !current.contains(address));
    _batch.removeWhere((address, _) => !current.contains(address));
    _previous?.removeWhere((address, _) => !current.contains(address));
    if (!running && _latest.isEmpty) return;
    // A replacement may leave the old endpoint reachable through a different
    // alias, or affect a row whose dial already finished. Check the full batch.
    final present = rows.map(_key).toSet();
    final run = _run;
    if (run != null && !present.containsAll(run.keys)) {
      // Never publish a removed row's attempt under a surviving alias.
      // Other pages may already have fresh history for that same address.
      for (final entry in run.entries) {
        if (!present.contains(entry.key)) _batch.remove(entry.value);
      }
      return cancel();
    }
    if (!allowed) return cancel();
    _latest.removeWhere((key, _) => !present.contains(key));
  }

  Future<void> start(Iterable<Profile> profiles) async {
    if (running || !allowed) return;
    // Freeze the filtered selection. Revalidate rows captured by an open
    // menu, since a subscription refresh can replace them before a tap.
    final current = client.profiles.map(_key).toSet();
    final run = <_ProfileKey, _Address>{};
    for (final p in profiles) {
      final key = _key(p);
      if (!current.contains(key)) continue;
      if (_address(p) case final address?) run[key] = address;
    }
    final jobs = run.values.toSet().toList();
    if (jobs.isEmpty) return;
    _validated = null;
    _run = run;
    _previous = {..._results, ..._batch};
    _batch.clear();
    _latest.clear();
    total = jobs.length;
    _pending.addAll(jobs);
    notifyListeners();
    var cursor = 0;
    Future<void> worker() async {
      while (_run == run && cursor < jobs.length) {
        final address = jobs[cursor++];
        final dial = _Dial();
        _active[dial] = address;
        final ms = await dial.measure(_connect, address);
        _active.remove(dial);
        if (_run != run) return;
        _pending.remove(address);
        _batch[address] = _Sample(ms);
        notifyListeners();
      }
    }

    await Future.wait(List.generate(min(4, total), (_) => worker()));
    if (_run == run) {
      for (final entry in run.entries) {
        if (_batch[entry.value]?.milliseconds case final ms?) {
          _latest[entry.key] = ms;
        }
      }
      _publish();
      _run = null;
      _previous = null;
      notifyListeners();
    }
  }

  // Commit only validated measurements. A stopped batch keeps its finished
  // attempts in session history, but can never suggest a profile.
  void _publish() {
    _batch.forEach((address, sample) {
      if ((_results[address]?.order ?? -1) < sample.order) {
        _results[address] = sample;
      }
    });
  }

  void cancel() {
    if (!running && _latest.isEmpty && _batch.isEmpty) return;
    if (running) _publish();
    _batch.clear();
    _latest.clear();
    _run = null;
    _previous = null;
    _pending.clear();
    for (final dial in _active.keys) {
      dial.cancel();
    }
    _active.clear();
    notifyListeners();
  }

  @override
  void dispose() {
    client.removeListener(_clientChanged);
    cancel();
    super.dispose();
  }
}

class _Dial {
  ConnectionTask<Socket>? _task;
  bool _cancelled = false;

  void cancel() {
    if (_cancelled) return;
    _cancelled = true;
    _task?.cancel();
  }

  Future<int?> measure(MobileTcpConnect connect, _Address address) async {
    Future<int> open() async {
      final watch = Stopwatch()..start();
      final task = await connect(address.$1, address.$2);
      _task = task;
      if (_cancelled) task.cancel();
      final socket = await task.socket;
      final ms = watch.elapsedMilliseconds;
      socket.destroy();
      return ms;
    }

    try {
      return await open().timeout(const Duration(seconds: 3));
    } on TimeoutException {
      cancel();
      return null;
    } catch (_) {
      return null;
    }
  }
}
