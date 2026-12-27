import 'dart:async';

import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter/gestures.dart' show kDoubleTapTimeout;
import 'package:flutter/material.dart';

import 'arena_icons.dart';
import 'client.dart';
import 'mobile_probes.dart';
import 'subscription_agent.dart';
import 'subscription_review_dialog.dart';

/// The home card only measures on demand. A run belongs to one selection,
/// one immutable set of candidates and one visible route.
class MobileQuickActions extends StatefulWidget {
  MobileQuickActions({
    required this.client,
    this.connect,
    this.onChoose,
    this.onServers,
  }) : super(key: ObjectKey(client));

  final VelumClient client;
  final MobileTcpConnect? connect;
  final ValueChanged<Profile>? onChoose;
  final VoidCallback? onServers;

  @override
  State<MobileQuickActions> createState() => _MobileQuickActionsState();
}

class _MobileQuickActionsState extends State<MobileQuickActions> {
  VelumClient get client => widget.client;
  Profile? get current => client.profiles.elementAtOrNull(client.selected);
  Subscription? get source => client.subscriptions
      .where((s) => s.id == current?.subscriptionId)
      .firstOrNull;
  Iterable<Profile> group(Profile profile) =>
      client.profiles.where((p) => p.subscriptionId == profile.subscriptionId);

  late final MobileProbes probes;
  late final AppLifecycleListener lifecycle;
  ({Profile profile, List<Profile> targets, bool auto})? run;
  Timer? doubleTap;
  bool saving = false;
  bool refreshing = false;
  Profile? subject;
  String? result;
  bool updateResult = false;
  (int, int)? resultSession;
  Object? activeRequest;

  bool get activeEndpoint =>
      client.androidVpn &&
      client.running &&
      !client.busy &&
      client.activeProfile.isNotEmpty &&
      !client.activeProfileMismatch;

  bool get updating =>
      refreshing ||
      client.updatingSubscriptions.contains(current?.subscriptionId);
  bool get busy => updating || saving || run != null || activeRequest != null;
  bool get canRefresh =>
      !busy &&
      !client.profileSelectionLocked &&
      !client.activeProfileMismatch &&
      client.updatingSubscriptions.isEmpty &&
      (client.running || probes.allowed);

  @override
  void initState() {
    super.initState();
    probes = MobileProbes(client, connect: widget.connect);
    lifecycle = AppLifecycleListener(onInactive: cancel);
    client.addListener(changed);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (ModalRoute.isCurrentOf(context) == false) cancel();
  }

  void changed() {
    final pending = run;
    if (pending != null &&
        (!probes.allowed ||
            updating ||
            current != pending.profile ||
            pending.auto &&
                !listEquals(
                  pending.targets,
                  group(pending.profile).toList(),
                ))) {
      cancel();
    }
    final session = resultSession;
    if (subject != current ||
        (session != null &&
            (!activeEndpoint || session != client.diagnosticSession)) ||
        (session == null && !probes.allowed && !updateResult)) {
      subject = null;
      result = null;
      resultSession = null;
      activeRequest = null;
    }
  }

  void cancel() {
    if (run == null && activeRequest == null) return;
    doubleTap?.cancel();
    probes.cancel();
    setState(() {
      run = null;
      activeRequest = null;
    });
  }

  @override
  void dispose() {
    doubleTap?.cancel();
    lifecycle.dispose();
    client.removeListener(changed);
    probes.dispose();
    super.dispose();
  }

  Future<void> pingActive() async {
    final profile = current;
    if (busy ||
        profile == null ||
        !activeEndpoint ||
        !profile.tcpProbeSupported) {
      return;
    }
    final request = Object();
    setState(() {
      activeRequest = request;
      resultSession = client.diagnosticSession;
      subject = profile;
      updateResult = false;
      result = null;
    });
    String text;
    try {
      final ms = await client.pingActiveAndroidEndpoint();
      text = ms == null
          ? 'Не удалось измерить TCP до сервера'
          : 'Пинг TCP · $ms мс';
    } on UnsupportedError {
      text = 'Пинг TCP недоступен для этого подключения';
    }
    if (!mounted || activeRequest != request) return;
    setState(() {
      activeRequest = null;
      if (activeEndpoint &&
          current == profile &&
          resultSession == client.diagnosticSession) {
        result = text;
      }
    });
  }

  Future<void> measure({required bool auto}) async {
    final profile = current;
    if (busy || profile == null || !probes.allowed) return;
    if (auto && doubleTap?.isActive == true) return;
    final targets = auto ? group(profile).toList() : [profile];
    updateResult = false;
    resultSession = null;
    if (probes.count(targets) == 0) {
      setState(() {
        subject = profile;
        result = 'Нет серверов для проверки TCP';
      });
      return;
    }
    // A very fast local TCP success can finish between two taps.
    if (auto) doubleTap = Timer(kDoubleTapTimeout, () => doubleTap = null);
    setState(() {
      run = (profile: profile, targets: targets, auto: auto);
      result = null;
    });
    await probes.start(targets);
    // Cancelled workers can finish after the next tap on the same profile.
    if (!mounted || run?.targets != targets) return;
    changed();
    if (run == null) return;
    final best = probes.best(targets);
    run = null;
    subject = profile;
    if (!auto || best == null) {
      setState(() {
        result = auto
            ? 'Нет доступных серверов TCP'
            : 'Пинг ${probes.label(profile)}';
      });
      return;
    }
    final label = probes.label(best);
    if (best != profile) {
      setState(() => saving = true);
      try {
        // Never start or switch a live tunnel from an automatic choice.
        final applied = await client.selectAutomatic(
          profile,
          best,
          allowed: () => mounted && probes.allowed && !updating,
        );
        if (!applied) return;
      } catch (_) {
        if (mounted) setState(() => result = 'Не удалось сохранить выбор');
        return;
      } finally {
        if (mounted) setState(() => saving = false);
      }
    }
    if (!mounted || current != best || !probes.allowed) return;
    setState(() {
      subject = best;
      result = 'Выбран лучший · $label';
    });
  }

  Future<void> refresh() async {
    final sub = source;
    final profile = current;
    if (!canRefresh || sub == null || profile == null) return;
    final before = group(profile).map((p) => p.id).toSet();
    setState(() {
      refreshing = true;
      resultSession = null;
      result = null;
    });
    var failed = false;
    try {
      await client.updateSubscription(sub.id);
    } catch (_) {
      failed = true;
    }
    if (!mounted) return;
    setState(() => refreshing = false);
    final latest = client.subscriptions
        .where((s) => s.id == sub.id)
        .firstOrNull;
    if (latest == null ||
        latest.url != sub.url ||
        latest.userAgent != sub.userAgent ||
        (sub.fullXray && !latest.fullXray)) {
      return;
    }
    final shrink = DeclinedReply.change(latest.error);
    final String message;
    if (shrink != null) {
      message =
          'Ответ отклонён · ${shrink.after} вместо ${shrink.before}. Прежний список сохранён.';
    } else if (failed || latest.error.isNotEmpty) {
      message = 'Не удалось обновить подписку';
    } else if (latest.lastUpdated == null ||
        latest.lastUpdated == sub.lastUpdated) {
      message = 'Обновление не подтверждено';
    } else {
      final added = group(profile).where((p) => !before.contains(p.id)).length;
      message = latest.fullXray && !sub.fullXray
          ? 'Полный список · серверов ${group(profile).length}'
          : 'Подписка обновлена · новых серверов $added';
    }
    // A provider can remove the selected row even if the total grew. The
    // service retains its session and the active card may disappear entirely.
    if (client.activeProfileMismatch || current?.subscriptionId != sub.id) {
      if (client.indexOf(profile) < 0 || client.activeProfileMismatch) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text(message)));
      }
      return;
    }
    setState(() {
      subject = current;
      updateResult = true;
      result = message;
    });
  }

  @override
  Widget build(BuildContext context) {
    final profile = current;
    if (profile == null) return const SizedBox.shrink();
    final colors = Theme.of(context).colorScheme;
    final canMeasure = !busy && probes.allowed;
    final message = switch (client.state) {
      _ when saving => 'Сохраняем выбор…',
      _ when updating => 'Обновляем подписку…',
      _ when activeRequest != null => 'Измеряем TCP до сервера…',
      _ when run != null => null,
      'offline' => 'Дождитесь проверки статуса VPN',
      _ when result != null => result,
      _ when activeEndpoint && profile.tcpProbeSupported =>
        'Автоподбор доступен при выключенном VPN',
      _ when !profile.tcpProbeSupported => MobileProbes.lastLabel(
        client,
        profile,
      ),
      _ when !probes.allowed =>
        'Пинг и автоподбор доступны при выключенном VPN',
      _ => MobileProbes.lastLabel(client, profile),
    };

    final explanation = profile.subscriptionId == null
        ? 'Автоподбор по задержке TCP среди добавленных вручную серверов'
        : 'Автоподбор по задержке TCP в текущей подписке';

    Widget action(String label, String icon, VoidCallback? onTap) => TextButton(
      onPressed: onTap,
      style: TextButton.styleFrom(
        minimumSize: const Size(64, 54),
        backgroundColor: colors.primary.withValues(alpha: .08),
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
        textStyle: Theme.of(context).textTheme.labelMedium,
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          ArenaGlyph(icon, size: 18),
          const SizedBox(height: 4),
          Text(label, textAlign: TextAlign.center),
        ],
      ),
    );

    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
      child: Column(
        children: [
          Wrap(
            alignment: WrapAlignment.center,
            spacing: 6,
            runSpacing: 4,
            children: [
              action(
                'Пинг',
                'Activity',
                !busy && activeEndpoint && profile.tcpProbeSupported
                    ? pingActive
                    : canMeasure && profile.tcpProbeSupported
                    ? () => measure(auto: false)
                    : null,
              ),
              Tooltip(
                message: explanation,
                child: action(
                  'Автоподбор',
                  'Sparkles',
                  canMeasure ? () => measure(auto: true) : null,
                ),
              ),
              if (source != null)
                action('Обновить', 'RefreshCw', canRefresh ? refresh : null),
            ],
          ),
          if (run != null)
            ListenableBuilder(
              listenable: probes,
              builder: (_, _) => TextButton.icon(
                onPressed: cancel,
                icon: const Icon(Icons.close, size: 18),
                label: Text(
                  'Отмена · TCP ${probes.completed} из ${probes.total}',
                ),
              ),
            )
          else if (message != null)
            Semantics(
              liveRegion: true,
              child: Padding(
                padding: const EdgeInsets.only(top: 6),
                child: Text(
                  message,
                  textAlign: TextAlign.center,
                  style: Theme.of(context).textTheme.bodySmall,
                ),
              ),
            ),
          if (source case final sub?
              when updateResult && result != null && !busy)
            TextButton(
              onPressed: () => reviewSubscription(
                context,
                client,
                sub,
                preferFullXray: true,
              ),
              child: Text(
                sub.fullXray
                    ? 'Проверить ответ подписки'
                    : 'Видны не все серверы?',
              ),
            ),
          if (client.profiles.length > 1 && widget.onServers != null) ...[
            if (canMeasure && message == null)
              Padding(
                padding: const EdgeInsets.only(top: 6),
                child: Text(
                  explanation,
                  textAlign: TextAlign.center,
                  style: Theme.of(context).textTheme.bodySmall,
                ),
              ),
            const Divider(),
            _HomeServers(
              client: client,
              onChoose: busy || client.profileSelectionLocked
                  ? null
                  : widget.onChoose,
              onServers: widget.onServers!,
            ),
          ],
        ],
      ),
    );
  }
}

class _HomeServers extends StatelessWidget {
  const _HomeServers({
    required this.client,
    required this.onChoose,
    required this.onServers,
  });

  final VelumClient client;
  final ValueChanged<Profile>? onChoose;
  final VoidCallback onServers;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final rows = client.profiles;
    final source = rows[client.selected].subscriptionId;
    // Keep the current group first without sorting or copying the whole feed.
    Iterable<(int, Profile)> alternatives() sync* {
      for (final sameSource in [true, false]) {
        for (final (index, row) in rows.indexed) {
          if (index != client.selected &&
              (row.subscriptionId == source) == sameSource) {
            yield (index, row);
          }
        }
      }
    }

    String subtitle(Profile row) {
      final id = row.subscriptionId;
      final title = id == null
          ? 'Вручную'
          : client.subscriptions.where((s) => s.id == id).firstOrNull?.title;
      return [
        row.protocol,
        if (title != null &&
            title.isNotEmpty &&
            !sensitiveSubscriptionText(title))
          title,
        ?MobileProbes.lastLabel(client, row),
      ].join(' · ');
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        TextButton(
          onPressed: onServers,
          style: TextButton.styleFrom(minimumSize: const Size(48, 48)),
          child: Row(
            children: [
              Expanded(child: Text('Все серверы · ${rows.length}')),
              const ArenaGlyph('ChevronRight', size: 18),
            ],
          ),
        ),
        for (final (index, row) in alternatives().take(4))
          ListTile(
            key: ObjectKey(row),
            contentPadding: const EdgeInsets.symmetric(horizontal: 10),
            horizontalTitleGap: 10,
            minLeadingWidth: 20,
            minTileHeight: 52,
            dense: true,
            enabled: onChoose != null,
            onTap: () => onChoose?.call(row),
            leading: Icon(
              row.favorite ? Icons.star : Icons.radio_button_unchecked,
              size: 20,
              semanticLabel: row.favorite ? 'В избранном' : null,
            ),
            title: Text(
              '№${index + 1} · ${sensitiveSubscriptionText(row.name) ? row.protocol : row.name}',
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: theme.textTheme.titleSmall,
            ),
            subtitle: Text(
              subtitle(row),
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
            ),
          ),
      ],
    );
  }
}
