part of 'client.dart';

/// One manual operation per client, with an identity shared by neither
/// the next screen nor the next native command. Nothing is persisted.
final class _AndroidCheck {
  _AndroidCheck(this.owner);

  static int _next = 0;
  final int id = ++_next;
  final Object owner;
  final cancelled = Completer<Map<String, dynamic>>();
}

extension AndroidProxyCheck on VelumClient {
  void cancelAndroidProxyCheck(Object owner) {
    if (identical(_androidCheck?.owner, owner)) _cancelCurrentCheck();
  }

  void _cancelCurrentCheck() {
    final job = _androidCheck;
    if (job == null) return;
    _androidCheck = null;
    job.cancelled.complete(const {});
    unawaited(_cancelNative(job.id));
  }

  Future<void> _cancelNative(int id) async {
    try {
      await _request('cancelProxyCheck', {
        'id': id,
      }).timeout(const Duration(seconds: 2));
    } catch (_) {
      // The service also cancels on pause, VPN commands and revocation.
      // The invalidated ticket cannot publish a result to this client.
    }
  }

  /// Omitting [candidate] checks only the currently active outbound.
  /// A candidate check cannot start a VPN or apply provider routing.
  Future<int?> checkAndroidProxy({
    required Object owner,
    Profile? candidate,
  }) async {
    if (!androidVpn || _androidCheck != null || _closing || _disposed || busy) {
      return null;
    }
    final selectedProfile = profiles.elementAtOrNull(selected);
    final session = diagnosticSession;
    final source = status['activeSource'];
    final active = activeProfile;
    final profile = candidate ?? selectedProfile;
    if (selectedProfile == null || profile == null) return null;

    bool current() {
      if (_disposed ||
          _closing ||
          busy ||
          diagnosticSession != session ||
          profiles.elementAtOrNull(selected) != selectedProfile) {
        return false;
      }
      if (candidate == null) {
        return running &&
            active.isNotEmpty &&
            activeProfile == active &&
            source == status['activeSource'] &&
            !activeProfileMismatch;
      }
      return (state == 'disconnected' || state == 'error') &&
          profiles.contains(candidate);
    }

    if (!current()) return null;
    if (!profile.proxyCheckSupported) throw UnsupportedError('proxyCheck');
    final job = _androidCheck = _AndroidCheck(owner);
    int? measured;
    var unsupported = false;
    try {
      final request = <String, dynamic>{
        'id': job.id,
        if (candidate != null)
          'request': jsonEncode(
            _connectBody(
              candidate,
              {...settings, 'routeMode': 'global', 'rules': const []},
              rules: const [],
              providerRules: true,
              requireLinuxTunUdpLease: false,
            ),
          )
        else ...{
          'activeProfile': active,
          'activeSource': ?source,
        },
      };
      final reply = await Future.any([
        _request('proxyCheck', request),
        job.cancelled.future,
      ]).timeout(const Duration(seconds: 14));
      final ms = reply['latencyMs'];
      if (reply.length == 1 && ms is int && ms >= 1 && ms <= 8000) {
        measured = ms;
      }
    } on TimeoutException {
      if (_androidCheck == job) _cancelCurrentCheck();
      return null;
    } on UnsupportedError {
      unsupported = true;
    } catch (_) {
      // Verification failure doesn't imply the VPN was disconnected.
    }
    try {
      if (_androidCheck != job || !current()) return null;
      if (candidate == null) {
        // A latency sample alone is not session state. Only apply a fresh
        // snapshot while the operation still owns the same active profile.
        final revision = ++_daemonRevision;
        try {
          final fresh = await Future.any([
            _request('status'),
            job.cancelled.future,
          ]).timeout(const Duration(seconds: 3));
          if (_androidCheck != job || !current()) return null;
          if (revision == _daemonRevision) {
            _apply(fresh);
            notifyListeners();
          }
        } catch (_) {
          return null;
        }
      }
      if (_androidCheck != job || !current()) return null;
      if (unsupported) throw UnsupportedError('proxyCheck');
      return measured;
    } finally {
      if (_androidCheck == job) _androidCheck = null;
    }
  }
}
