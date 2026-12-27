import 'models.dart';

const _maxChecks = 6;
const _maxSuccesses = 3;

/// [tcpMs] must refer to the just-completed TCP batch. Only [measure] can
/// establish a winner, by returning the elapsed time for proxied HTTPS.
/// The caller owns the deadline and cancellation of the outstanding request.
Future<({Profile profile, int ms, int checked, int succeeded})?>
selectMobileHttps({
  required Iterable<Profile> candidates,
  required Profile? selected,
  required int? Function(Profile) tcpMs,
  required Future<int?> Function(Profile) measure,
  required bool Function() cancelled,
  void Function(int completed, int total)? onProgress,
}) async {
  if (cancelled()) return null;
  final queue = _shortlist(candidates, selected, tcpMs);
  if (queue.isEmpty || cancelled()) return null;

  ({Profile profile, int ms})? best;
  var checked = 0;
  var succeeded = 0;
  onProgress?.call(0, queue.length);
  for (final profile in queue) {
    if (cancelled()) return null;
    int? ms;
    try {
      ms = await measure(profile);
    } catch (_) {
      // A single broken profile must not stop the remaining checks.
    }
    if (cancelled()) return null;
    if (ms != null && ms >= 0) {
      succeeded++;
      if (best == null ||
          ms < best.ms ||
          ms == best.ms && profile == selected) {
        best = (profile: profile, ms: ms);
      }
    }
    checked++;
    onProgress?.call(checked, queue.length);
    if (succeeded == _maxSuccesses) break;
  }
  if (cancelled() || best == null) return null;
  return (
    profile: best.profile,
    ms: best.ms,
    checked: checked,
    succeeded: succeeded,
  );
}

List<Profile> _shortlist(
  Iterable<Profile> candidates,
  Profile? selected,
  int? Function(Profile) tcpMs,
) {
  final ranked = <({Profile profile, int? ms, int index})>[];
  for (final (index, profile) in candidates.toSet().indexed) {
    if (!profile.proxyCheckSupported) continue;
    final udp = !profile.tcpProbeSupported;
    final ms = udp ? null : tcpMs(profile);
    if (!udp && (ms == null || ms < 0)) continue;
    ranked.add((profile: profile, ms: ms, index: index));
  }
  ranked.sort((a, b) {
    if (a.index == b.index) return 0;
    if ((a.ms == null) != (b.ms == null)) return a.ms == null ? 1 : -1;
    final byTime = (a.ms ?? 0).compareTo(b.ms ?? 0);
    if (byTime != 0) return byTime;
    if (a.profile == selected) return -1;
    if (b.profile == selected) return 1;
    return a.index.compareTo(b.index);
  });

  // One profile per endpoint each round. Credentials, transport and TLS
  // settings can differ between siblings, so retry them if space remains.
  final groups = <(String, int, bool), List<Profile>>{};
  Profile? firstUdp;
  for (final row in ranked) {
    final p = row.profile;
    final host = p.server;
    final udp = row.ms == null;
    if (udp) firstUdp ??= p;
    final key = (host.contains(':') ? host : host.toLowerCase(), p.port, udp);
    (groups[key] ??= []).add(p);
  }
  final queue = <Profile>[];
  for (var round = 0; queue.length < _maxChecks; round++) {
    final before = queue.length;
    for (final group in groups.values) {
      if (round < group.length) queue.add(group[round]);
      if (queue.length == _maxChecks) break;
    }
    if (before == queue.length) break;
  }
  // Give UDP a chance even when the first TCP candidates all succeed.
  if (firstUdp != null && !queue.take(_maxSuccesses).contains(firstUdp)) {
    queue.remove(firstUdp);
    queue.insert(_maxSuccesses - 1, firstUdp);
    if (queue.length > _maxChecks) queue.removeLast();
  }
  return queue;
}
