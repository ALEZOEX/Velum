import 'dart:async';

import 'package:flutter/material.dart';

import 'client.dart';
import 'mobile_https_selection.dart';
import 'mobile_probes.dart';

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
            const SizedBox(height: 12),
            Text(
              https
                  ? '${tcp ? "Сначала измерим TCP. " : ""}Проверим доступ к example.com по HTTPS через несколько серверов. До 6 запросов за 30 секунд. Расходуется трафик.'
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
  String? progress;
  bool _cancelled = false;
  bool timedOut = false;

  String get failure => timedOut
      ? 'Время проверки HTTPS истекло · выбор не изменён'
      : 'HTTPS не прошёл · выбор не изменён';

  void cancel() {
    if (_cancelled) return;
    _cancelled = true;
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
    final deadline = Timer(const Duration(seconds: 30), () {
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
          progress = 'HTTPS $done из $total';
          update();
        },
      );
      return best == null
          ? null
          : (profile: best.profile, label: 'Выбран по HTTPS · ${best.ms} мс');
    } finally {
      deadline.cancel();
    }
  }
}
