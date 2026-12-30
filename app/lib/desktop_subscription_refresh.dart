import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter/material.dart';

import 'client.dart';
import 'subscription_labels.dart';

/// Only individual, user-initiated refreshes offer a TCP check.
Future<void> refreshDesktopSubscription(
  BuildContext context,
  VelumClient client,
  Subscription source, {
  required bool Function() stillVisible,
}) async {
  Subscription? current() =>
      client.subscriptions.where((s) => s.id == source.id).firstOrNull;
  if (!stillVisible() ||
      current() != source ||
      client.updatingSubscriptions.contains(source.id)) {
    return;
  }

  // updateSubscription can finish normally after a stale response is discarded.
  // A deleted and reimported source can even have the same URL-derived ID.
  Subscription? replacement;
  var stale = false;
  void observe() {
    final next = current();
    if (next == null ||
        next.url != source.url ||
        (replacement != null && next != replacement)) {
      stale = true;
    } else if (next != source) {
      replacement = next;
    }
  }

  client.addListener(observe);
  try {
    await client.updateSubscription(source.id);
    observe();
  } finally {
    client.removeListener(observe);
  }
  final updated = replacement;
  if (!context.mounted ||
      !stillVisible() ||
      ModalRoute.isCurrentOf(context) == false ||
      stale ||
      updated == null ||
      updated.error.isNotEmpty ||
      updated.lastUpdated == null ||
      updated.lastUpdated == source.lastUpdated ||
      client.updatingSubscriptions.contains(source.id)) {
    return;
  }

  final rows = _rows(client, updated);
  final session = client.diagnosticSession;
  await showDialog<void>(
    context: context,
    builder: (_) => _RefreshDialog(
      client: client,
      source: updated,
      rows: rows,
      current: () =>
          context.mounted &&
          stillVisible() &&
          client.diagnosticSession == session &&
          current() == updated &&
          !client.updatingSubscriptions.contains(updated.id),
    ),
  );
}

List<Profile> _rows(VelumClient client, Subscription source) =>
    client.profiles.where((p) => p.subscriptionId == source.id).toList();

class _RefreshDialog extends StatefulWidget {
  const _RefreshDialog({
    required this.client,
    required this.source,
    required this.rows,
    required this.current,
  });

  final VelumClient client;
  final Subscription source;
  final List<Profile> rows;
  final bool Function() current;

  @override
  State<_RefreshDialog> createState() => _RefreshDialogState();
}

class _RefreshDialogState extends State<_RefreshDialog> {
  VelumClient get client => widget.client;
  final targets = <Profile>[];
  String? blocked;
  bool checking = false;
  Map<Profile, int>? replies;

  @override
  void initState() {
    super.initState();
    final seen = <(String, int)>{};
    for (final row in widget.rows) {
      if (!row.tcpProbeSupported) continue;
      final host = row.server;
      final port = row.port;
      if (host.isEmpty || port < 1 || port > 65535) continue;
      if (seen.add((host.contains(':') ? host : host.toLowerCase(), port))) {
        targets.add(row);
      }
    }
    blocked = _reason();
    client.addListener(_changed);
  }

  @override
  void dispose() {
    client.removeListener(_changed);
    super.dispose();
  }

  String? _reason() {
    if (!widget.current() ||
        !listEquals(widget.rows, _rows(client, widget.source))) {
      return 'Данные изменились. Обновите подписку ещё раз.';
    }
    if (targets.isEmpty) return 'Нет серверов для проверки TCP.';
    if (client.state == 'offline') return 'Служба недоступна.';
    if (client.state != 'disconnected' ||
        client.protectionMayBeActive ||
        client.profileSelectionLocked) {
      return 'Проверка доступна только при отключённом VPN.';
    }
    if (client.pinging && !checking) return 'Уже идёт другая проверка TCP.';
    return null;
  }

  void _changed() {
    if (blocked != null) return;
    final reason = _reason();
    if (reason != null) setState(() => blocked = reason);
  }

  Future<void> _check() async {
    final route = ModalRoute.of(context)!;
    if (checking || replies != null || !route.isCurrent) return;
    _changed();
    if (blocked != null) return;
    setState(() => checking = true);
    bool allowed() =>
        mounted &&
        route.isCurrent &&
        blocked == null &&
        widget.current() &&
        client.state == 'disconnected' &&
        !client.protectionMayBeActive &&
        !client.profileSelectionLocked;
    try {
      final result = await client.probeAutomatic(targets, allowed: allowed);
      if (!mounted || !route.isCurrent) return;
      _changed();
      if (allowed()) setState(() => replies = result);
    } catch (_) {
      if (mounted) setState(() => blocked = 'Не удалось проверить TCP.');
    } finally {
      if (mounted) setState(() => checking = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final result = replies;
    final finished = blocked != null || result != null;
    return AlertDialog(
      scrollable: true,
      title: const Text('Подписка обновлена'),
      content: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(
            subscriptionLabels(client.subscriptions)[widget.source.id] ??
                'Подписка',
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
          ),
          const SizedBox(height: 12),
          if (blocked != null)
            Text(blocked!)
          else ...[
            Text(
              result != null
                  ? 'Ответили по TCP · ${result.length} из ${targets.length}'
                  : checking
                  ? 'Проверяем TCP…'
                  : 'Адресов для проверки TCP · ${targets.length}',
            ),
            const SizedBox(height: 8),
            const Text(
              'Проверяется только доступность порта. '
              'Работу ключа и VPN это не подтверждает.',
            ),
            const SizedBox(height: 12),
            if (checking) const LinearProgressIndicator(),
            SizedBox(
              width: 360,
              height: 48.0 * targets.length.clamp(1, 4),
              child: ListView.builder(
                primary: false,
                itemCount: targets.length,
                itemBuilder: (_, index) {
                  final profile = targets[index];
                  final host = profile.server;
                  final address = host.contains(':') ? '[$host]' : host;
                  final ms = result?[profile];
                  return Padding(
                    padding: const EdgeInsets.symmetric(vertical: 8),
                    child: Row(
                      children: [
                        Expanded(
                          child: Text(
                            '$address:${profile.port}',
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                            textDirection: TextDirection.ltr,
                          ),
                        ),
                        if (result != null)
                          Text(ms == null ? 'Нет ответа' : '$ms мс'),
                      ],
                    ),
                  );
                },
              ),
            ),
          ],
        ],
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: Text(finished ? 'Закрыть' : 'Отмена'),
        ),
        if (!finished && !checking)
          FilledButton(onPressed: _check, child: const Text('Проверить TCP')),
      ],
    );
  }
}
