import 'dart:async';

import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter/gestures.dart' show kDoubleTapTimeout;
import 'package:flutter/material.dart';

import 'arena_icons.dart';
import 'client.dart';
import 'mobile_auto_check.dart';
import 'mobile_probes.dart';
import 'mobile_source_commands.dart';
import 'mobile_source_labels.dart';
import 'subscription_privacy.dart' show profileFileTooLargeMessage;
import 'subscription_review_dialog.dart';

/// The home card only measures on demand. A run belongs to one selection,
/// one immutable set of candidates and one visible route.
class MobileQuickActions extends StatefulWidget {
  MobileQuickActions({
    required this.client,
    this.connect,
    this.home,
    this.sourceHome,
  }) : super(key: ObjectKey(client));

  final VelumClient client;
  final MobileTcpConnect? connect;

  /// Keep probe ownership here even when the lazy server rows scroll off
  /// screen. The surrounding home and the buttons share the same busy state.
  final Widget Function(Widget actions, bool busy, Widget? review)? home;
  final Widget Function(
    Widget actions,
    bool busy,
    Widget? review,
    MobileSourceCommands commands,
  )?
  sourceHome;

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

  List<Profile> autoTargets(Profile profile, Subscription? sub) {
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
    Subscription? provider,
    (int, int) session,
  })?
  run;
  bool asking = false;
  bool checkingHttps = false;
  Timer? doubleTap;
  bool saving = false;
  String? refreshingId;
  ({Subscription provider, String text})? feedback;

  Profile? subject;
  String? result;
  Subscription? refreshedSource;
  (int, int)? resultSession;
  Object? activeRequest;

  Subscription? lookup(String id) =>
      client.subscriptions.where((s) => s.id == id).firstOrNull;

  Iterable<Profile> membersOf(Subscription sub) =>
      client.profiles.where((p) => p.subscriptionId == sub.id);

  bool available(Subscription sub) =>
      mounted &&
      ModalRoute.of(context)?.isCurrent != false &&
      identical(lookup(sub.id), sub);

  bool get canPingGroup =>
      !busy && probes.allowed && client.updatingSubscriptions.isEmpty;

  bool get activeEndpoint =>
      client.androidVpn &&
      client.running &&
      !client.busy &&
      client.activeProfile.isNotEmpty &&
      !client.activeProfileMismatch;

  bool get updating =>
      refreshingId != null ||
      client.updatingSubscriptions.contains(current?.subscriptionId);
  bool get busy =>
      client.selectingProfile ||
      asking ||
      updating ||
      saving ||
      run != null ||
      activeRequest != null;
  bool get canRefresh =>
      !busy &&
      !client.profileSelectionLocked &&
      !client.activeProfileMismatch &&
      client.updatingSubscriptions.isEmpty &&
      (client.running || probes.allowed);

  @override
  void initState() {
    super.initState();
    probes = MobileProbes(client, connect: widget.connect)
      ..addListener(progress);
    lifecycle = AppLifecycleListener(onInactive: cancel);
    client.addListener(changed);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (ModalRoute.isCurrentOf(context) == false) cancel();
  }

  void progress() {
    if (run?.provider != null && probes.running) setState(() {});
  }

  void changed() {
    final provider = feedback?.provider;
    if (provider != null && !identical(provider, lookup(provider.id))) {
      feedback = null;
    }
    final pending = run;
    if (pending != null &&
        (!probes.allowed ||
            updating ||
            current != pending.profile ||
            pending.session != client.diagnosticSession ||
            pending.provider != null &&
                (!identical(lookup(pending.provider!.id), pending.provider) ||
                    client.updatingSubscriptions.isNotEmpty) ||
            pending.auto != null &&
                !listEquals(
                  pending.targets,
                  autoTargets(pending.profile, pending.provider),
                ) ||
            pending.auto == null &&
                pending.provider != null &&
                !listEquals(
                  pending.targets,
                  membersOf(pending.provider!).toList(),
                ))) {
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

  Future<void> measure({required bool auto, Subscription? provider}) async {
    final profile = current;
    if (busy || profile == null || !probes.allowed) return;
    if (auto && doubleTap?.isActive == true) return;
    final session = client.diagnosticSession;
    // The tapped group may belong to another subscription. Retain the exact
    // source across the picker, probes and queued write, even on a refresh
    // that returns identical transports under a different policy.
    final sub = auto ? provider ?? source : null;
    if (sub != null && (!available(sub) || !canPingGroup)) return;
    if (provider != null && provider.autoTransports.isEmpty) return;
    final targets = auto ? autoTargets(profile, sub) : [profile];
    if (targets.isEmpty) {
      if (sub != null) {
        setState(
          () => feedback = (
            provider: sub,
            text: 'Участники группы скрыты или недоступны. Проверьте подписку.',
          ),
        );
      }
      return;
    }
    bool valid() =>
        mounted &&
        session == client.diagnosticSession &&
        current == profile &&
        probes.allowed &&
        !updating &&
        (sub == null ||
            (available(sub) && client.updatingSubscriptions.isEmpty)) &&
        (!auto || listEquals(targets, autoTargets(profile, sub)));
    final MobileAutoCheck? batch;
    if (auto) {
      feedback = null;
      asking = true;
      final mode = await chooseMobileCheck(
        context,
        providerCount: sub?.autoTransports.isNotEmpty == true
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
      run = (
        profile: profile,
        targets: targets,
        auto: batch,
        session: session,
        provider: sub,
      );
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
        if (sub != null && sub.id != current?.subscriptionId) {
          feedback = (provider: sub, text: failure);
        }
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

  Future<void> pingGroup(Subscription sub) async {
    if (!available(sub) || !canPingGroup) return;
    final profile = current;
    if (profile == null) return;
    final targets = membersOf(sub).toList();
    if (!targets.any((p) => p.tcpProbeSupported)) {
      setState(() => feedback = (provider: sub, text: 'Нет серверов TCP'));
      return;
    }
    final session = client.diagnosticSession;
    setState(() {
      feedback = null;
      run = (
        profile: profile,
        targets: targets,
        auto: null,
        session: session,
        provider: sub,
      );
    });
    await probes.start(targets);
    if (!mounted || run?.targets != targets) return;
    setState(() {
      run = null;
      if (!canPingGroup ||
          !available(sub) ||
          current != profile ||
          session != client.diagnosticSession) {
        return;
      }
      final summary = probes.summary(targets);
      feedback = (
        provider: sub,
        text: 'TCP · ответили ${summary.answered} из ${summary.total}',
      );
    });
  }

  MobileSourceCommands commands() {
    final pending = run;
    final pingingId = pending?.auto == null ? pending?.provider?.id : null;
    final choosingId = pending?.auto != null ? pending?.provider?.id : null;
    void stop() {
      if (mounted && run?.targets == pending?.targets) cancel();
    }

    return MobileSourceCommands(
      refresh: canRefresh ? refresh : null,
      ping: canPingGroup ? pingGroup : null,
      chooseAuto: canPingGroup
          ? (sub) => measure(auto: true, provider: sub)
          : null,
      choosingId: choosingId,
      cancelAuto: choosingId != null && !saving ? stop : null,
      autoProgress: choosingId == null
          ? null
          : saving
          ? 'Сохраняем выбор…'
          : pending!.auto!.progress ??
                'TCP ${probes.completed} из ${probes.total}',
      refreshingId: refreshingId,
      pingingId: pingingId,
      feedbackId: pingingId ?? feedback?.provider.id,
      feedback: pingingId == null
          ? feedback?.text
          : 'TCP ${probes.completed} из ${probes.total}',
      cancelPing: pingingId == null ? null : stop,
    );
  }

  Future<void> refresh(Subscription sub) async {
    if (!available(sub) || !canRefresh) return;
    final profile = current;
    if (profile == null) return;
    final selected = profile.subscriptionId == sub.id;
    final members = membersOf(sub);
    final before = members.map((p) => p.id).toSet();
    setState(() {
      refreshingId = sub.id;
      feedback = null;
      if (selected) {
        refreshedSource = null;
        resultSession = null;
        result = null;
      }
    });
    var failed = false;
    try {
      await client.updateSubscription(sub.id);
    } catch (_) {
      failed = true;
    }
    if (!mounted) return;
    setState(() => refreshingId = null);
    final latest = lookup(sub.id);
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
      final added = members.where((p) => !before.contains(p.id)).length;
      message = latest.fullXray && !sub.fullXray
          ? 'Полный список · серверов ${members.length}'
          : [
              'Подписка обновлена · новых серверов $added',
              if (!latest.fullXray && !latest.originalOnly)
                ?client.discoveryMessage(latest),
            ].join('\n');
    }
    if (!selected) {
      setState(() => feedback = (provider: latest, text: message));
      return;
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
    final compact = widget.sourceHome != null;
    final colors = Theme.of(context).colorScheme;
    final canMeasure = !busy && probes.allowed;
    final message = switch (client.state) {
      _ when saving => 'Сохраняем выбор…',
      _
          when updating &&
              (refreshingId == null ||
                  refreshingId == profile.subscriptionId) =>
        'Обновляем подписку…',
      _ when checkingHttps => null,
      _ when activeRequest != null => 'Измеряем TCP до сервера…',
      _ when run != null => null,
      'offline' => 'Дождитесь проверки статуса VPN',
      _ when result != null => result,
      _
          when compact &&
              client.profiles.length > 1 &&
              activeEndpoint &&
              profile.tcpProbeSupported &&
              profile.proxyCheckSupported =>
        null,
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

    final narrow = MediaQuery.sizeOf(context).width < 360;
    Widget action(String label, String icon, VoidCallback? onTap) => TextButton(
      onPressed: onTap,
      style: TextButton.styleFrom(
        minimumSize: compact ? const Size.square(48) : const Size(64, 54),
        foregroundColor: compact ? colors.onSurface : null,
        backgroundColor: compact
            ? colors.surfaceContainerHigh
            : colors.primary.withValues(alpha: .08),
        padding: EdgeInsets.symmetric(
          horizontal: compact
              ? 2
              : narrow
              ? 4
              : 8,
          vertical: 6,
        ),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
        textStyle: Theme.of(context).textTheme.labelMedium,
      ),
      child: compact
          ? Row(
              mainAxisSize: MainAxisSize.min,
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                ArenaGlyph(icon, size: 16),
                const SizedBox(width: 4),
                Flexible(child: Text(label, textAlign: TextAlign.center)),
              ],
            )
          : Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                ArenaGlyph(icon, size: 18),
                const SizedBox(height: 4),
                Text(label, textAlign: TextAlign.center),
              ],
            ),
    );

    final showHttps = activeEndpoint && profile.proxyCheckSupported;
    final buttons = [
      action(
        'Пинг',
        'Activity',
        !busy && activeEndpoint && profile.tcpProbeSupported
            ? measureActive
            : canMeasure && profile.tcpProbeSupported
            ? () => measure(auto: false)
            : null,
      ),
      if (showHttps)
        Tooltip(
          message: 'Автоподбор доступен при выключенном VPN',
          child: action(
            'Проверить HTTPS',
            'Shield',
            !busy ? () => measureActive(https: true) : null,
          ),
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
      if (!compact && subscription != null)
        action(
          'Обновить',
          'RefreshCw',
          canRefresh ? () => refresh(subscription) : null,
        ),
    ];
    final review =
        subscription != null &&
            !busy &&
            (offerXray ||
                identical(subscription, refreshedSource) && result != null)
        ? TextButton(
            style: TextButton.styleFrom(minimumSize: const Size.square(48)),
            onPressed: () => reviewSubscription(
              context,
              client,
              subscription,
              preferFullXray:
                  !subscription.fullXray && !subscription.originalOnly,
            ),
            child: Text(
              subscription.fullXray || subscription.originalOnly
                  ? 'Проверить ответ подписки'
                  : 'Видны не все серверы?',
              textAlign: TextAlign.center,
            ),
          )
        : null;
    final actions = Padding(
      padding: EdgeInsets.symmetric(horizontal: compact ? 0 : 8, vertical: 4),
      child: Column(
        children: [
          LayoutBuilder(
            builder: (context, box) {
              if (box.maxWidth < (compact ? 170 : 266) ||
                  MediaQuery.textScalerOf(context).scale(12) > 15) {
                return Wrap(
                  alignment: WrapAlignment.center,
                  spacing: 6,
                  runSpacing: 4,
                  children: buttons,
                );
              }
              // Keep the tap areas aligned. The active tunnel offers a longer
              // HTTPS check in place of automatic selection.
              return IntrinsicHeight(
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  spacing: 6,
                  children: [
                    for (final (index, button) in buttons.indexed)
                      Expanded(
                        flex: compact
                            ? (index == 0 ? 2 : 3)
                            : showHttps
                            ? const [5, 9, 6][index]
                            : 1,
                        child: button,
                      ),
                  ],
                ),
              );
            },
          ),
          if (checkingHttps)
            TextButton.icon(
              onPressed: cancel,
              icon: const Icon(Icons.close, size: 18),
              label: const Text('Отмена · Проверяем HTTPS…'),
            )
          else if (run != null &&
              (run?.auto != null || run?.provider == null) &&
              !saving)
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
          if (!compact && canMeasure && providerAuto)
            Padding(
              padding: const EdgeInsets.only(top: 6),
              child: Text(
                explanation,
                textAlign: TextAlign.center,
                style: Theme.of(context).textTheme.bodySmall,
              ),
            ),
          if (!compact &&
              widget.home == null &&
              subscription != null &&
              (client.profiles.length > 1 || subscription.importFormat != null))
            Text(
              'Серверов в подписке · ${sourceSummary(subscription).count}',
              textAlign: TextAlign.center,
              style: Theme.of(context).textTheme.bodySmall,
            ),
          if (!compact && widget.home == null && review != null) review,
        ],
      ),
    );
    return widget.sourceHome?.call(actions, busy, review, commands()) ??
        widget.home?.call(actions, busy, review) ??
        actions;
  }
}
