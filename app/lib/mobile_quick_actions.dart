import 'dart:async';

import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter/gestures.dart' show kDoubleTapTimeout;
import 'package:flutter/material.dart';

import 'arena_icons.dart';
import 'client.dart';
import 'mobile_auto_check.dart';
import 'mobile_probes.dart';
import 'mobile_source_labels.dart';
import 'subscription_agent.dart';
import 'subscription_privacy.dart' show profileFileTooLargeMessage;
import 'subscription_review_dialog.dart';

/// The home card only measures on demand. A run belongs to one selection,
/// one immutable set of candidates and one visible route.
class MobileQuickActions extends StatefulWidget {
  MobileQuickActions({
    required this.client,
    this.connect,
    this.onChoose,
    this.onServers,
    this.onSource,
  }) : super(key: ObjectKey(client));

  final VelumClient client;
  final MobileTcpConnect? connect;
  final ValueChanged<Profile>? onChoose;
  final VoidCallback? onServers;
  final ValueChanged<String>? onSource;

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

  // Refreshes and hidden rows replace the subscription. Traffic samples
  // keep it intact, so they need neither a profile scan nor an Auto probe.
  Subscription? _countedSource;
  int _profileCount = 0;
  var _sourceSummary = (count: 0, hasVless: false);

  ({int count, bool hasVless}) sourceSummary(Subscription sub) {
    if (!identical(sub, _countedSource) ||
        _profileCount != client.profiles.length) {
      _countedSource = sub;
      _profileCount = client.profiles.length;
      var count = 0;
      var hasVless = false;
      for (final p in client.profiles) {
        if (p.subscriptionId != sub.id) continue;
        count++;
        if (p.uri.startsWith('vless://')) hasVless = true;
      }
      _sourceSummary = (count: count, hasVless: hasVless);
    }
    return _sourceSummary;
  }

  Widget sourceCount(Subscription sub) {
    final label = 'Серверов в подписке · ${sourceSummary(sub).count}';
    final onSource = widget.onSource;
    if (onSource == null) {
      return Text(
        label,
        textAlign: TextAlign.center,
        style: Theme.of(context).textTheme.bodySmall,
      );
    }
    return TextButton.icon(
      style: TextButton.styleFrom(minimumSize: const Size.square(48)),
      onPressed: () {
        if (identical(sub, source)) onSource(sub.id);
      },
      iconAlignment: IconAlignment.end,
      icon: const Icon(Icons.chevron_right, size: 20),
      label: client.subscriptions.length > 1
          ? Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  mobileSourceLabels(client.subscriptions)[sub.id]!,
                  textAlign: TextAlign.center,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
                Text(label, textAlign: TextAlign.center),
              ],
            )
          : Text(label, textAlign: TextAlign.center),
    );
  }

  List<Profile> autoTargets(Profile profile) {
    final sub = source;
    if (sub != null) {
      final members = client.providerAutoCandidates(sub);
      if (members.isNotEmpty || sub.autoTransports.isNotEmpty) {
        return members.where((p) => p.subscriptionId == sub.id).toList();
      }
    }
    return group(profile).toList();
  }

  late final MobileProbes probes;
  late final AppLifecycleListener lifecycle;
  ({
    Profile profile,
    List<Profile> targets,
    MobileAutoCheck? auto,
    (int, int) session,
  })?
  run;
  bool asking = false;
  bool checkingHttps = false;
  Timer? doubleTap;
  bool saving = false;
  bool refreshing = false;
  Profile? subject;
  String? result;
  Subscription? refreshedSource;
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
  bool get busy =>
      asking || updating || saving || run != null || activeRequest != null;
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
            pending.session != client.diagnosticSession ||
            pending.auto != null &&
                !listEquals(pending.targets, autoTargets(pending.profile)))) {
      cancel();
    }
    final session = resultSession;
    if (subject != current ||
        (refreshedSource != null && !identical(source, refreshedSource)) ||
        (session != null &&
            (!activeEndpoint || session != client.diagnosticSession)) ||
        (session == null && !probes.allowed && refreshedSource == null)) {
      refreshedSource = null;
      subject = null;
      result = null;
      resultSession = null;
      stopActive();
    }
  }

  void stopActive() {
    final request = activeRequest;
    activeRequest = null;
    if (request != null && checkingHttps) {
      client.cancelAndroidProxyCheck(request);
    }
    checkingHttps = false;
  }

  void cancel() {
    if (run == null && activeRequest == null) return;
    doubleTap?.cancel();
    run?.auto?.cancel();
    probes.cancel();
    setState(() {
      run = null;
      stopActive();
    });
  }

  @override
  void dispose() {
    doubleTap?.cancel();
    lifecycle.dispose();
    client.removeListener(changed);
    stopActive();
    run?.auto?.cancel();
    probes.dispose();
    super.dispose();
  }

  Future<void> measureActive({bool https = false}) async {
    final profile = current;
    if (busy ||
        profile == null ||
        !activeEndpoint ||
        (https ? !profile.proxyCheckSupported : !profile.tcpProbeSupported)) {
      return;
    }
    final request = Object();
    setState(() {
      activeRequest = request;
      checkingHttps = https;
      resultSession = client.diagnosticSession;
      subject = profile;
      refreshedSource = null;
      result = null;
    });
    String text;
    try {
      if (https) {
        final ms = await client.checkAndroidProxy(owner: request);
        text = ms == null
            ? 'HTTPS не прошёл · проверьте сервер'
            : 'HTTPS · $ms мс';
      } else {
        final ms = await client.pingActiveAndroidEndpoint();
        text = ms == null
            ? 'Не удалось измерить TCP до сервера'
            : 'Пинг TCP · $ms мс';
      }
    } on UnsupportedError {
      text = https
          ? 'HTTPS недоступен для этого подключения'
          : 'Пинг TCP недоступен для этого подключения';
    } catch (_) {
      text = https
          ? 'HTTPS не прошёл · повторите проверку'
          : 'Не удалось измерить TCP до сервера';
    }
    if (!mounted || activeRequest != request) return;
    setState(() {
      activeRequest = null;
      checkingHttps = false;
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
    final session = client.diagnosticSession;
    final targets = auto ? autoTargets(profile) : [profile];
    bool valid() =>
        mounted &&
        session == client.diagnosticSession &&
        current == profile &&
        probes.allowed &&
        !updating &&
        (!auto || listEquals(targets, autoTargets(profile)));
    final MobileAutoCheck? batch;
    if (auto) {
      asking = true;
      final mode = await chooseMobileCheck(
        context,
        providerCount: source?.autoTransports.isNotEmpty == true
            ? targets.length
            : null,
        tcp: probes.count(targets) > 0,
        https: targets.any((p) => p.proxyCheckSupported),
      );
      asking = false;
      if (!mounted) return;
      setState(() {});
      if (mode == null || !valid()) return;
      batch = MobileAutoCheck(probes, targets, profile, mode);
      doubleTap = Timer(kDoubleTapTimeout, () => doubleTap = null);
    } else {
      batch = null;
    }
    setState(() {
      subject = profile;
      refreshedSource = null;
      resultSession = null;
      run = (profile: profile, targets: targets, auto: batch, session: session);
      result = null;
    });
    if (batch == null) {
      await probes.start(targets);
      if (!mounted || run?.targets != targets) return;
      setState(() {
        run = null;
        if (valid()) result = 'Пинг ${probes.label(profile)}';
      });
      return;
    }
    final choice = await batch.measure(() => setState(() {}));
    if (!mounted || run?.targets != targets) return;
    if (!valid()) return cancel();
    if (choice == null) {
      final failure = batch.mode == MobileCheckMode.https
          ? batch.failure
          : 'Нет доступных серверов TCP';
      setState(() {
        run = null;
        result = failure;
      });
      return;
    }
    final best = choice.profile;
    if (best != profile) {
      setState(() => saving = true);
      try {
        // Never start or switch a live tunnel from an automatic choice.
        final applied = await client.selectAutomatic(
          profile,
          best,
          allowed: () => run?.targets == targets && valid(),
        );
        if (!applied) return;
      } catch (_) {
        if (mounted) setState(() => result = 'Не удалось сохранить выбор');
        return;
      } finally {
        if (mounted) {
          setState(() {
            saving = false;
            run = null;
          });
        }
      }
    }
    if (!mounted || current != best || !probes.allowed) return;
    setState(() {
      subject = best;
      run = null;
      result = choice.label;
    });
  }

  Future<void> refresh() async {
    final sub = source;
    final profile = current;
    if (!canRefresh || sub == null || profile == null) return;
    final before = group(profile).map((p) => p.id).toSet();
    setState(() {
      refreshedSource = null;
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
        latest.originalOnly != sub.originalOnly ||
        (sub.fullXray && !latest.fullXray)) {
      return;
    }
    final shrink = DeclinedReply.change(latest.error);
    final String message;
    if (shrink != null) {
      message =
          'Ответ отклонён · ${shrink.after} вместо ${shrink.before}. Прежний список сохранён.';
    } else if (latest.error == profileFileTooLargeMessage) {
      message = profileFileTooLargeMessage;
    } else if (failed || latest.error.isNotEmpty) {
      message = 'Не удалось обновить подписку';
    } else if (latest.lastUpdated == null ||
        latest.lastUpdated == sub.lastUpdated) {
      message = 'Обновление не подтверждено';
    } else {
      final added = group(profile).where((p) => !before.contains(p.id)).length;
      message = latest.fullXray && !sub.fullXray
          ? 'Полный список · серверов ${group(profile).length}'
          : [
              'Подписка обновлена · новых серверов $added',
              if (!latest.fullXray && !latest.originalOnly)
                ?client.discoveryMessage(latest),
            ].join('\n');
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
      refreshedSource = latest;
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
      _ when checkingHttps => null,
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

    final subscription = source;
    final providerAuto = subscription?.autoTransports.isNotEmpty == true;
    final showServers = client.profiles.length > 1 && widget.onServers != null;
    final offerXray =
        subscription != null &&
        offerMobileXrayReview(
          subscription,
          hasVless: sourceSummary(subscription).hasVless,
          notice: client.discoveryMessage(subscription),
        );
    final explanation = providerAuto
        ? 'Автоподбор по HTTPS или TCP в группе Auto провайдера'
        : profile.subscriptionId == null
        ? 'Автоподбор по HTTPS или TCP среди добавленных вручную серверов'
        : 'Автоподбор по HTTPS или TCP в текущей подписке';

    final narrow = showServers && MediaQuery.sizeOf(context).width < 360;
    Widget action(String label, String icon, VoidCallback? onTap) => TextButton(
      onPressed: onTap,
      style: TextButton.styleFrom(
        minimumSize: const Size(64, 54),
        backgroundColor: colors.primary.withValues(alpha: .08),
        padding: EdgeInsets.symmetric(horizontal: narrow ? 4 : 8, vertical: 6),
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
                    ? measureActive
                    : canMeasure && profile.tcpProbeSupported
                    ? () => measure(auto: false)
                    : null,
              ),
              if (activeEndpoint && profile.proxyCheckSupported)
                action(
                  'Проверить HTTPS',
                  'Shield',
                  !busy ? () => measureActive(https: true) : null,
                )
              else
                Tooltip(
                  message: explanation,
                  child: action(
                    'Автоподбор',
                    'Sparkles',
                    canMeasure ? () => measure(auto: true) : null,
                  ),
                ),
              if (subscription != null)
                action('Обновить', 'RefreshCw', canRefresh ? refresh : null),
            ],
          ),
          if (checkingHttps)
            TextButton.icon(
              onPressed: cancel,
              icon: const Icon(Icons.close, size: 18),
              label: const Text('Отмена · Проверяем HTTPS…'),
            )
          else if (run != null && !saving)
            ListenableBuilder(
              listenable: probes,
              builder: (_, _) => TextButton.icon(
                onPressed: cancel,
                icon: const Icon(Icons.close, size: 18),
                label: Text(
                  run?.auto?.progress == null
                      ? 'Отмена · TCP ${probes.completed} из ${probes.total}'
                      : 'Отмена · ${run?.auto?.progress}',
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
          if (activeEndpoint && !profile.wireGuard && !busy)
            Text(
              'Запрос к example.com расходует трафик',
              textAlign: TextAlign.center,
              style: Theme.of(context).textTheme.bodySmall,
            ),
          if (canMeasure && (providerAuto || message == null && showServers))
            Padding(
              padding: const EdgeInsets.only(top: 6),
              child: Text(
                explanation,
                textAlign: TextAlign.center,
                style: Theme.of(context).textTheme.bodySmall,
              ),
            ),
          if (showServers) ...[
            const Divider(),
            _HomeServers(
              client: client,
              onChoose: busy || client.profileSelectionLocked
                  ? null
                  : widget.onChoose,
              onServers: widget.onServers!,
            ),
          ],
          if (subscription != null &&
              (client.profiles.length > 1 || subscription.importFormat != null))
            sourceCount(subscription),
          if (subscription case final sub?
              when !busy &&
                  (offerXray ||
                      identical(subscription, refreshedSource) &&
                          result != null))
            TextButton(
              onPressed: () => reviewSubscription(
                context,
                client,
                sub,
                preferFullXray: !sub.fullXray && !sub.originalOnly,
              ),
              child: Text(
                sub.fullXray || sub.originalOnly
                    ? 'Проверить ответ подписки'
                    : 'Видны не все серверы?',
              ),
            ),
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
    const previewLimit = 4;
    final rows = client.profiles;
    final source = rows[client.selected].subscriptionId;
    // Stable feed order within each group. Stop once the preview is full.
    Iterable<(int, Profile)> alternatives() sync* {
      for (final (index, row) in rows.indexed) {
        if (index != client.selected && row.favorite) yield (index, row);
      }
      for (final sameSource in [true, false]) {
        for (final (index, row) in rows.indexed) {
          if (index != client.selected &&
              !row.favorite &&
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
        ?MobileProbes.lastLabel(client, row),
        if (title != null &&
            title.isNotEmpty &&
            !sensitiveSubscriptionText(title))
          title,
      ].join(' · ');
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        TextButton(
          onPressed: onServers,
          style: TextButton.styleFrom(
            minimumSize: const Size(48, 48),
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
          ),
          child: Row(
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text('Все серверы · ${rows.length}'),
                    if (rows.length - 1 > previewLimit)
                      Text(
                        'Ниже только часть списка',
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: theme.colorScheme.onSurfaceVariant,
                        ),
                      ),
                  ],
                ),
              ),
              const ArenaGlyph('ChevronRight', size: 18),
            ],
          ),
        ),
        for (final (index, row) in alternatives().take(previewLimit))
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
              color: row.favorite && onChoose != null
                  ? theme.colorScheme.primary
                  : null,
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
