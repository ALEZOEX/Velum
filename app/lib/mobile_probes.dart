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
  static final _history = Expando<Map<_Address, int?>>();
  late final _results = _history[client] ??= <_Address, int?>{};
  final _addresses = Expando<_Address>();
  Map<_Address, int?>? _previous;
  final _pending = <_Address>{};
  final _active = <_Dial, _Address>{};
  Object? _run;
  int total = 0;
  int get completed => total - _pending.length;
  bool get running => _run != null;
  bool get allowed =>
      client.androidVpn &&
      !client.busy &&
      (client.state == 'disconnected' || client.state == 'error');

  // Profile is immutable. Avoid decoding every VMess JSON again on each
  // progress frame, even when sorting a full subscription.
  _Address? _address(Profile p) {
    if (_addresses[p] case final cached?) return cached;
    if (!p.tcpProbeSupported) return null;
    return _addresses[p] = (p.server, p.port);
  }

  Set<_Address> _targets(Iterable<Profile> profiles) =>
      profiles.map(_address).nonNulls.toSet();

  int count(Iterable<Profile> profiles) => _targets(profiles).length;

  String? label(Profile profile) {
    final address = _address(profile);
    if (address == null) return 'UDP · TCP не проверяется';
    if (_pending.contains(address)) {
      return _active.containsValue(address) ? 'Проверка TCP…' : 'В очереди TCP';
    }
    if (!_results.containsKey(address)) return null;
    final ms = _results[address];
    if (ms == null) return 'TCP · нет соединения';
    return 'TCP · ${ms == 0 ? '<1' : ms} мс';
  }

  void sort(List<Profile> profiles) {
    // Keep the list still under the user's finger until the batch finishes.
    final values = _previous ?? _results;
    final times = {for (final p in profiles) p: values[_address(p)]};
    profiles.sort((a, b) {
      final order = (times[a] ?? 1 << 30).compareTo(times[b] ?? 1 << 30);
      if (order != 0) return order;
      return a.name.toLowerCase().compareTo(b.name.toLowerCase());
    });
  }

  void _clientChanged() {
    if (!running && _results.isEmpty) return;
    final current = _targets(client.profiles);
    _results.removeWhere((address, _) => !current.contains(address));
    if (running && (!allowed || !current.containsAll(_pending))) cancel();
  }

  Future<void> start(Iterable<Profile> profiles) async {
    if (running || !allowed) return;
    // Freeze the filtered selection. Revalidate rows captured by an open
    // menu, since a subscription refresh can replace them before a tap.
    final jobs = _targets(
      profiles.where((p) {
        final index = client.indexOf(p);
        return index >= 0 && client.profiles[index].uri == p.uri;
      }),
    ).toList();
    if (jobs.isEmpty) return;
    final run = _run = Object();
    _previous = Map.of(_results);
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
        _results[address] = ms;
        notifyListeners();
      }
    }

    await Future.wait(List.generate(min(4, total), (_) => worker()));
    if (_run == run) {
      _run = null;
      _previous = null;
      notifyListeners();
    }
  }

  void cancel() {
    if (!running) return;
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
