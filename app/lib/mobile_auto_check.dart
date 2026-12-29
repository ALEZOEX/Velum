import 'dart:async';

import 'package:flutter/material.dart';

import 'client.dart';
import 'mobile_https_selection.dart';
import 'mobile_probes.dart';

const _httpsSeconds = 30;

enum MobileCheckMode { https, tcp }

Future<MobileCheckMode?> chooseMobileCheck(
  BuildContext context, {
  required bool tcp,
  required bool https,
  int? providerCount,
}) => showModalBottomSheet<MobileCheckMode>(
  context: context,
  isScrollControlled: true,
  useSafeArea: true,
  builder: (context) {
    void close([MobileCheckMode? mode]) {
      if (ModalRoute.isCurrentOf(context) == true) Navigator.pop(context, mode);
    }

    return SafeArea(
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(20),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text('Автоподбор', style: Theme.of(context).textTheme.titleLarge),
            const SizedBox(height: 8),
            const Text('Выберем сервер без запуска VPN.'),
            if (providerCount != null)
              Text('Серверов в группе Auto провайдера · $providerCount'),
            if (providerCount != null)
              const Text(
                'Выбор один раз. Во время подключения сервер сам не сменится.',
              ),
            const SizedBox(height: 12),
            Text(
              https
                  ? '${tcp ? "Сначала измерим задержку по TCP. " : ""}Проверим доступ к example.com по HTTPS через несколько серверов. До 6 запросов. На этап HTTPS отводится $_httpsSeconds с. Расходуется трафик.'
                  : 'Нет серверов для проверки HTTPS.',
            ),
            const SizedBox(height: 8),
            FilledButton(
              onPressed: https ? () => close(MobileCheckMode.https) : null,
              child: const Text(
                'Проверить через серверы',
                textAlign: TextAlign.center,
              ),
            ),
            const SizedBox(height: 12),
            Text(
              tcp
                  ? 'Быстрый замер задержки до сервера. Доступ к сайтам и данные входа не проверяются.'
                  : 'В этой группе нет серверов для проверки TCP.',
            ),
            const SizedBox(height: 8),
            OutlinedButton(
              onPressed: tcp ? () => close(MobileCheckMode.tcp) : null,
              child: const Text('Только TCP'),
            ),
            TextButton(onPressed: close, child: const Text('Отмена')),
          ],
        ),
      ),
    );
  },
);

/// A single, explicitly requested batch. The TCP stage may share an address,
/// but HTTPS authenticates each shortlisted profile separately.
class MobileAutoCheck {
  MobileAutoCheck(this.probes, this.targets, this.selected, this.mode);

  final MobileProbes probes;
  final List<Profile> targets;
  final Profile selected;
  final MobileCheckMode mode;
  int _checked = 0;
  int _total = 0;
  int _remaining = _httpsSeconds;

  // Null keeps the callers' live TCP counter and progress bar during preflight.
  String? get progress =>
      _total == 0 ? null : 'HTTPS $_checked из $_total · до $_remaining с';
  bool _cancelled = false;
  Timer? _deadline;
  bool timedOut = false;

  String get failure {
    if (timedOut) {
      return 'Время проверки HTTPS истекло · проверено $_checked из $_total · выбор не изменён';
    }
    if (_total == 0) {
      return 'После замера TCP нет кандидатов для HTTPS · выбор не изменён';
    }
    return 'Проверено $_checked из $_total · HTTPS не прошёл · выбор не изменён';
  }

  void cancel() {
    if (_cancelled) return;
    _cancelled = true;
    _deadline?.cancel();
    probes.cancel();
    if (progress != null) probes.client.cancelAndroidProxyCheck(this);
  }

  Future<({Profile profile, String label})?> measure(
    VoidCallback update,
  ) async {
    await probes.start(targets);
    if (_cancelled || !probes.allowed) return null;
    if (mode == MobileCheckMode.tcp) {
      final profile = probes.best(targets);
      return profile == null
          ? null
          : (
              profile: profile,
              label: 'Выбран лучший · ${probes.label(profile)}',
            );
    }
    _deadline = Timer.periodic(const Duration(seconds: 1), (timer) {
      _remaining = _httpsSeconds - timer.tick;
      if (_remaining > 0) {
        update();
        return;
      }
      timedOut = true;
      cancel();
    });
    try {
      final best = await selectMobileHttps(
        candidates: targets,
        selected: selected,
        tcpMs: probes.latestMs,
        measure: (p) =>
            probes.client.checkAndroidProxy(owner: this, candidate: p),
        cancelled: () => _cancelled || !probes.allowed,
        onProgress: (done, total) {
          _checked = done;
          _total = total;
          update();
        },
      );
      return best == null
          ? null
          : (profile: best.profile, label: 'Выбран по HTTPS · ${best.ms} мс');
    } finally {
      _deadline?.cancel();
    }
  }
}
