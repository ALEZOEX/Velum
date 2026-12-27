import 'dart:async';

import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:velum/mobile_https_selection.dart';
import 'package:velum/models.dart';

void main() {
  final rows = List.generate(
    10,
    (i) => Profile('trojan://fake@s$i.invalid:443', 'Server $i'),
  );
  int rank(Profile p) => rows.indexOf(p);

  test(
    'only HTTPS decides, selected wins a tie, and three successes stop the run',
    () async {
      final checked = <Profile>[];
      final progress = <(int, int)>[];
      final result = await selectMobileHttps(
        candidates: rows.reversed,
        selected: rows[3],
        tcpMs: rank,
        cancelled: () => false,
        measure: (p) async {
          checked.add(p);
          return [null, 100, 25, 25, 1][rank(p)];
        },
        onProgress: (done, total) => progress.add((done, total)),
      );
      expect(checked, rows.take(4));
      expect(progress, [(0, 6), (1, 6), (2, 6), (3, 6), (4, 6)]);
      expect(result, (profile: rows[3], ms: 25, checked: 4, succeeded: 3));
    },
  );

  test('failures are isolated, bounded and never fall back to TCP', () async {
    final checked = <Profile>[];
    final result = await selectMobileHttps(
      candidates: rows,
      selected: rows.first,
      tcpMs: rank,
      cancelled: () => false,
      measure: (p) async {
        checked.add(p);
        if (rank(p).isEven) throw TimeoutException('test');
        return rank(p) == 1 ? -1 : null;
      },
    );
    expect(checked, rows.take(6));
    expect(result, isNull);
  });

  for (final scheme in ['hy2', 'hysteria2']) {
    test(
      '$scheme competes before early stop, even sharing a TCP address',
      () async {
        final udp = Profile('$scheme://fake@s0.invalid:443', 'UDP');
        final checked = <Profile>[];
        final result = await selectMobileHttps(
          candidates: [...rows, udp],
          selected: null,
          tcpMs: (p) {
            expect(p, isNot(udp));
            return rank(p);
          },
          cancelled: () => false,
          measure: (p) async {
            checked.add(p);
            return p == udp ? 0 : 20;
          },
        );
        expect(checked, [rows[0], rows[1], udp]);
        expect(result, (profile: udp, ms: 0, checked: 3, succeeded: 3));
      },
    );
  }

  test('XHTTP H3 can win without TCP, ambiguous transport cannot', () async {
    const h3 = Profile(
      'vless://test@quic.invalid:443?type=xhttp&security=tls&alpn=h3',
      'HTTP/3',
    );
    const ambiguous = Profile(
      'vless://test@other.invalid:443?type=xhttp&type=ws&security=tls&alpn=h3',
      'Ambiguous',
    );
    final checked = <Profile>[];
    final result = await selectMobileHttps(
      candidates: [ambiguous, h3],
      selected: null,
      tcpMs: (_) => fail('A TCP probe cannot qualify a QUIC connection'),
      cancelled: () => false,
      measure: (p) async {
        checked.add(p);
        return 12;
      },
    );
    expect(checked, [h3]);
    expect(result?.profile, h3);
  });

  test('ignore WireGuard and stale TCP results, allow UDP alone', () async {
    const udp = Profile('hy2://fake@s0.invalid:443', 'UDP');
    final stale = rows.first.copyWith(latencyMs: 1);
    final checked = <Profile>[];
    final result = await selectMobileHttps(
      candidates: [const Profile('wireguard://fake', 'WG'), stale, udp],
      selected: stale,
      tcpMs: (p) => p == stale ? null : 1,
      cancelled: () => false,
      measure: (p) async {
        checked.add(p);
        return 2;
      },
    );
    expect(checked, [udp]);
    expect(result?.profile, udp);
  });

  test(
    'visit distinct servers then retry siblings with other credentials and SNI',
    () async {
      const sibling = Profile(
        'trojan://other@s0.invalid:443?sni=alt.invalid',
        'B',
      );
      const transport = Profile('trojan://fake@s0.invalid:443?type=ws', 'C');
      final checked = <Profile>[];
      final result = await selectMobileHttps(
        candidates: [rows[0], sibling, transport, rows[1]],
        selected: null,
        tcpMs: (p) => p == rows[1] ? 2 : 1,
        cancelled: () => false,
        measure: (p) async {
          checked.add(p);
          return p == transport ? 30 : null;
        },
      );
      expect(checked, [rows[0], rows[1], sibling, transport]);
      expect(result?.profile, transport);
    },
  );

  test(
    'freeze candidates and discard late HTTPS and previous winner on cancel',
    () {
      fakeAsync((clock) {
        final candidates = rows.toList();
        final checked = <Profile>[];
        final pending = Completer<int?>();
        final progress = <int>[];
        var cancelled = false;
        var completed = false;
        selectMobileHttps(
          candidates: candidates,
          selected: null,
          tcpMs: rank,
          cancelled: () => cancelled,
          onProgress: (done, total) => progress.add(done),
          measure: (p) {
            checked.add(p);
            return p == rows.first
                ? Future.delayed(const Duration(seconds: 1), () => 10)
                : pending.future;
          },
        ).then((value) {
          expect(value, isNull);
          completed = true;
        });
        candidates.clear();
        clock.flushMicrotasks();
        expect(checked, [rows.first]);
        clock.elapse(const Duration(seconds: 1));
        expect(checked, rows.take(2));
        cancelled = true;
        pending.complete(1);
        clock.flushMicrotasks();
        expect(completed, isTrue);
        expect(checked, rows.take(2));
        expect(progress, [0, 1]);
      });
    },
  );

  test(
    'cancellation in progress handler prevents dispatch or publication',
    () async {
      for (final stop in [0, 1]) {
        var calls = 0;
        var cancelled = false;
        final result = await selectMobileHttps(
          candidates: rows.take(1),
          selected: null,
          tcpMs: rank,
          cancelled: () => cancelled,
          measure: (_) async => ++calls,
          onProgress: (done, total) => cancelled = done == stop,
        );
        expect(calls, stop);
        expect(result, isNull);
      }
    },
  );
}
