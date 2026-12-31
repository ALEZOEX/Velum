import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'client.dart';
import 'connection_guard.dart';
import 'desktop_source_apps.dart';
import 'subscription_metadata.dart';
import 'desktop_subscription_delete.dart';
import 'desktop_subscription_refresh.dart';
import 'arena_icons.dart';
import 'arena_style.dart';
import 'arena_orb.dart';
import 'arena_traffic.dart';
import 'profile_numbers.dart';
import 'profile_title.dart';
import 'rotating_refresh.dart';
import 'network_mode_control.dart';
import 'mobile_subscription_link.dart';
import 'mobile_subscription_routing.dart';
import 'subscription_labels.dart';
import 'subscription_review_dialog.dart';

enum _ProviderAction { review, link, routing, delete }

/// Connection screen translated from Arena's ConnectionView and PowerOrb.
class ArenaConnection extends StatefulWidget {
  const ArenaConnection({
    super.key,
    required this.client,
    required this.onImport,
    required this.onSubscriptions,
    required this.onInspect,
    this.onQr,
    this.onOpenUrl,
  });
  final VelumClient client;
  final VoidCallback onImport;
  final VoidCallback onSubscriptions;
  final ValueChanged<int> onInspect;
  final VoidCallback? onQr;
  final ValueChanged<String>? onOpenUrl;
  @override
  State<ArenaConnection> createState() => _ArenaConnectionState();
}

class _ArenaConnectionState extends State<ArenaConnection> {
  VelumClient get client => widget.client;
  String? provider;
  bool collapsed = false;
  String sort = 'none';
  ColorScheme get colors => Theme.of(context).colorScheme;
  Color get acid => colors.primary;
  Color get muted => colors.onSurfaceVariant;
  bool get running => client.state == 'running';
  Profile? get selected => client.profiles.isEmpty
      ? null
      : client.profiles[client.selected.clamp(0, client.profiles.length - 1)];
  Future<void> perform(Future<void> Function() callback) async {
    try {
      await callback();
    } on FormatException catch (error) {
      if (mounted) note(error.message);
    } catch (_) {
      if (mounted) {
        note('Не удалось выполнить действие. Проверьте соединение со службой.');
      }
    }
  }

  void note(String value) =>
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text(value)));
  Widget label(
    String text, {
    double size = 12,
    Color? color,
    FontWeight weight = FontWeight.w500,
  }) => Text(
    text,
    style: TextStyle(fontSize: size, color: color, fontWeight: weight),
  );
  BoxDecoration decoration({bool selected = false, double radius = 24}) =>
      BoxDecoration(
        color: Theme.of(context).colorScheme.surfaceContainerLowest
            .withValues(alpha: .86),
        gradient: selected
            ? LinearGradient(
                colors: [
                  const Color(0xffa855f7).withValues(alpha: .20),
                  acid.withValues(alpha: .10),
                ],
              )
            : null,
        borderRadius: BorderRadius.circular(radius),
        border: Border.all(
          color: selected
              ? acid.withValues(alpha: .35)
              : const Color(0xffa855f7).withValues(alpha: .22),
        ),
      );
  Widget smallButton(
    IconData icon,
    String tooltip,
    VoidCallback? callback, {
    bool highlighted = false,
    bool rotating = false,
  }) => SizedBox(
    width: 32,
    height: 32,
    child: arenaLabeledIconButton(
      label: tooltip,
      padding: EdgeInsets.zero,
      onPressed: callback,
      style: IconButton.styleFrom(
        backgroundColor: colors.overlayInk.withValues(alpha: .05),
        side: BorderSide(color: colors.overlayInk.withValues(alpha: .10)),
      ),
      icon: RotatingRefresh(
        active: rotating,
        child: ArenaGlyph(
          _glyphName(icon),
          size: 15,
          color: highlighted ? acid : muted,
        ),
      ),
    ),
  );
  Subscription? _choosing;
  bool _autoCancelled = false;

  Subscription? _visibleProvider(bool hasStandalone) {
    final explicit = client.subscriptions
        .where((s) => s.id == provider)
        .firstOrNull;
    return explicit ??
        (hasStandalone ? null : client.subscriptions.firstOrNull);
  }

  void _showProvider(String? id) {
    setState(() {
      // A round trip between two replies must not revive the old batch.
      if (_choosing != null && id != _choosing!.id) _autoCancelled = true;
      provider = id;
    });
  }

  bool _canChoose(Subscription source) =>
      client.state == 'disconnected' &&
      !client.protectionMayBeActive &&
      !client.profileSelectionLocked &&
      !client.updatingSubscriptions.contains(source.id);

  Future<void> _chooseAuto(Subscription source, List<Profile> targets) async {
    final owner = client;
    final original = owner.profiles.elementAtOrNull(owner.selected);
    if (original == null || owner.pinging || _choosing != null) return;
    final session = owner.diagnosticSession;
    _autoCancelled = false;
    bool valid() =>
        !_autoCancelled &&
        mounted &&
        client == owner &&
        _visibleProvider(owner.profiles.any((p) => p.subscriptionId == null)) ==
            source &&
        session == owner.diagnosticSession &&
        original == owner.profiles.elementAtOrNull(owner.selected) &&
        _canChoose(source) &&
        listEquals(targets, owner.providerAutoCandidates(source));
    if (!valid()) return;
    void changed() {
      if (!valid()) _autoCancelled = true;
    }

    setState(() => _choosing = source);
    owner.addListener(changed);
    try {
      final replies = await owner.probeAutomatic(
        targets.where((p) => p.tcpProbeSupported).toList(),
        allowed: () => !_autoCancelled && mounted && client == owner,
      );
      if (!valid()) return;
      Profile? best;
      for (final p in targets) {
        final ms = replies[p];
        if (ms == null) continue;
        if (best == null ||
            ms < replies[best]! ||
            (ms == replies[best] && p == original)) {
          best = p;
        }
      }
      if (best == null) {
        note('Auto · ни один сервер не ответил по TCP');
        return;
      }
      final applied =
          best == original ||
          await owner.selectAutomatic(original, best, allowed: valid);
      if (mounted &&
          owner == client &&
          applied &&
          owner.profiles.elementAtOrNull(owner.selected) == best) {
        note(
          'Auto · выбран ${numberedProfileTitle(best, duplicateProfileNumbers(owner.profiles))} · TCP ${replies[best]} мс',
        );
      }
    } finally {
      owner.removeListener(changed);
      if (mounted) setState(() => _choosing = null);
    }
  }

  Widget _autoRow(Subscription source) {
    final targets = client.providerAutoCandidates(source);
    if (targets.isEmpty) return const SizedBox.shrink();
    final count = targets.where((p) => p.tcpProbeSupported).length;
    final available = count > 0 && _canChoose(source);
    return Wrap(
      alignment: WrapAlignment.spaceBetween,
      crossAxisAlignment: WrapCrossAlignment.center,
      spacing: 8,
      children: [
        Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            if (source.autoTitle.isNotEmpty)
              Text(source.autoTitle, maxLines: 2, overflow: TextOverflow.ellipsis,
                  style: TextStyle(color: acid, fontWeight: FontWeight.w700)),
            label(
              'Auto · TCP $count из ${targets.length}',
              weight: FontWeight.w700,
            ),
            label('Разовый выбор сервера', color: muted),
          ],
        ),
        if (count == 0)
          label('Проверка TCP недоступна', color: muted)
        else if (_choosing == source) ...[
          label(
            !client.pinging
                ? 'Завершаем проверку…'
                : _autoCancelled
                ? 'Отменяем проверку…'
                : 'Проверяем TCP…',
            color: muted,
          ),
          if (!_autoCancelled && client.pinging)
            TextButton(
              onPressed: () => setState(() => _autoCancelled = true),
              child: const Text('Отменить проверку'),
            ),
        ] else if (client.state == 'offline')
          label('Служба недоступна', color: muted)
        else if (client.protectionMayBeActive || client.state != 'disconnected')
          label('Для выбора отключите VPN', color: muted)
        else
          TextButton(
            onPressed: !available || client.pinging || _choosing != null
                ? null
                : () => perform(() => _chooseAuto(source, targets)),
            child: const Text('Проверить и выбрать'),
          ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) => AnimatedBuilder(
    animation: client,
    builder: (context, _) {
      final owner = client;
      final initialProvider = provider;
      final hasStandalone = client.profiles.any(
        (p) => p.subscriptionId == null,
      );
      final current = _visibleProvider(hasStandalone);
      final names = subscriptionLabels(client.subscriptions);
      final numbers = duplicateProfileNumbers(client.profiles);
      final visible = client.profiles
          .where((p) => p.subscriptionId == current?.id)
          .toList();
      final tcp = visible.where((p) => p.tcpProbeSupported).toList();
      if (sort == 'name') {
        visible.sort((a, b) => safeProfileTitle(a).compareTo(safeProfileTitle(b)));
      }
      if (sort == 'ping') {
        visible.sort(
          (a, b) => (a.tcpProbeSupported ? a.latencyMs ?? 999999 : 999999)
              .compareTo(b.tcpProbeSupported ? b.latencyMs ?? 999999 : 999999),
        );
      }
      return Align(
        alignment: Alignment.topCenter,
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 760),
          child: ListView(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 112),
            children: [
              _orb(numbers),
              if (client.message.isNotEmpty)
                Padding(
                  padding: const EdgeInsets.only(top: 8),
                  child: Text(
                    client.message,
                    style: TextStyle(
                      fontSize: 12,
                      color: Theme.of(context).colorScheme.error,
                    ),
                  ),
                ),
              NetworkModeControl(client: client),
              if (client.profiles.isEmpty && client.subscriptions.isEmpty)
                _empty()
              else ...[
                const SizedBox(height: 12),
                Wrap(
                  alignment: WrapAlignment.spaceBetween,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  spacing: 8,
                  runSpacing: 8,
                  children: [
                    label(
                      'ТЕКУЩИЙ ПРОВАЙДЕР',
                      size: 11,
                      color: muted,
                      weight: FontWeight.w700,
                    ),
                    if (client.subscriptions.length > 1 ||
                        (client.subscriptions.isNotEmpty && hasStandalone))
                      Wrap(
                        spacing: 6,
                        runSpacing: 6,
                        children: [
                          for (final sub in client.subscriptions)
                            _providerPill(
                              names[sub.id]!,
                              current?.id == sub.id,
                              () => _showProvider(sub.id),
                            ),
                          if (hasStandalone)
                            _providerPill(
                              'Мои серверы',
                              current == null,
                              () => _showProvider(null),
                            ),
                        ],
                      ),
                  ],
                ),
                const SizedBox(height: 10),
                Container(
                  decoration: decoration(),
                  padding: const EdgeInsets.all(16),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Row(
                        children: [
                          Expanded(
                            child: InkWell(
                              borderRadius: BorderRadius.circular(8),
                              onTap: () =>
                                  setState(() => collapsed = !collapsed),
                              child: Row(
                                children: [
                                  ArenaGlyph(
                                    collapsed ? 'ChevronRight' : 'ChevronDown',
                                    size: 16,
                                    color: muted,
                                  ),
                                  const SizedBox(width: 8),
                                  Flexible(
                                    child: Text(
                                      names[current?.id] ?? 'Мои серверы',
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: const TextStyle(
                                        fontSize: 16,
                                        fontWeight: FontWeight.w700,
                                      ),
                                    ),
                                  ),
                                  if (current == null) ...[
                                    const SizedBox(width: 8),
                                    Container(
                                      padding: const EdgeInsets.symmetric(
                                        horizontal: 6,
                                        vertical: 2,
                                      ),
                                      decoration: BoxDecoration(
                                        color: acid.withValues(alpha: .18),
                                        borderRadius: BorderRadius.circular(20),
                                      ),
                                      child: label(
                                        '${visible.length}',
                                        color: acid,
                                        size: 11,
                                        weight: FontWeight.w800,
                                      ),
                                    ),
                                  ],
                                ],
                              ),
                            ),
                          ),
                          const SizedBox(width: 6),
                          if (current != null) ...[
                            Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 10,
                                vertical: 6,
                              ),
                              decoration: BoxDecoration(
                                color: colors.overlayInk.withValues(alpha: .05),
                                border: Border.all(
                                  color: colors.overlayInk.withValues(
                                    alpha: .10,
                                  ),
                                ),
                                borderRadius: BorderRadius.circular(30),
                              ),
                              child: label(
                                current.autoUpdate
                                    ? subscriptionIntervalLabel(current.intervalMinutes, compact: true)
                                    : 'Вручную',
                                size: 11,
                                color: muted,
                              ),
                            ),
                            const SizedBox(width: 6),
                            smallButton(
                              Icons.refresh,
                              'Обновить подписку',
                              client.updatingSubscriptions.contains(current.id)
                                  ? null
                                  : () => perform(
                                      () => refreshDesktopSubscription(
                                        context,
                                        client,
                                        current,
                                        stillVisible: () =>
                                            owner == client &&
                                            provider == initialProvider,
                                      ),
                                    ),
                              rotating: client.updatingSubscriptions.contains(
                                current.id,
                              ),
                            ),
                          ] else
                            smallButton(
                              Icons.delete_outline,
                              'Очистить мои серверы',
                              client.busy || running
                                  ? null
                                  : () => _clearStandalone(visible),
                            ),
                          const SizedBox(width: 6),
                          if (current == null) ...[
                            smallButton(
                              Icons.swap_vert,
                              'Сортировка',
                              () => setState(
                                () => sort = sort == 'none'
                                    ? 'ping'
                                    : sort == 'ping'
                                    ? 'name'
                                    : 'none',
                              ),
                            ),
                            const SizedBox(width: 6),
                          ],
                          smallButton(
                            Icons.bolt,
                            tcp.isEmpty
                                ? 'Нет серверов для проверки TCP'
                                : 'Проверить пинг (TCP)',
                            client.pinging || tcp.isEmpty || _choosing != null
                                ? null
                                : () => perform(
                                    () => client.pingProfiles(
                                      tcp.map(client.profiles.indexOf).toList(),
                                    ),
                                  ),
                            highlighted: tcp.isNotEmpty && !client.pinging,
                          ),
                          const SizedBox(width: 6),
                          smallButton(
                            Icons.settings_outlined,
                            'Настройки подписки',
                            current == null
                                ? widget.onSubscriptions
                                : () => _providerSettings(current),
                          ),
                        ],
                      ),
                      if (current != null && current.autoTransports.isNotEmpty)
                        _autoRow(current),
                      if (current != null) ..._metadata(current),
                      if (!collapsed) ...[
                        const SizedBox(height: 14),
                        for (final profile in visible)
                          Padding(
                            padding: const EdgeInsets.only(bottom: 8),
                            child: _server(profile, numbers),
                          ),
                      ],
                    ],
                  ),
                ),
              ],
              const SizedBox(height: 16),
              Row(
                children: [
                  Expanded(
                    child: _action(
                      'Добавить',
                      Icons.add,
                      widget.onImport,
                      primary: true,
                    ),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: _action(
                      'Вставить',
                      Icons.content_paste_outlined,
                      () => perform(() async {
                        final data = await Clipboard.getData(
                          Clipboard.kTextPlain,
                        );
                        if (data?.text == null || data!.text!.trim().isEmpty) {
                          if (mounted) note('Буфер обмена пуст');
                          return;
                        }
                        await client.importText(data.text!);
                      }),
                    ),
                  ),
                  const SizedBox(width: 10),
                  SizedBox(
                    width: 44,
                    child: Tooltip(
                      message: 'Сканировать QR-код',
                      child: _action(
                        '',
                        Icons.qr_code_scanner,
                        widget.onQr ??
                            () => note(
                              'Сканирование QR пока недоступно в этой сборке',
                            ),
                      ),
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
      );
    },
  );
  Widget _providerPill(String title, bool active, VoidCallback callback) =>
      InkWell(
        onTap: callback,
        borderRadius: BorderRadius.circular(30),
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 3),
          decoration: BoxDecoration(
            color: active
                ? acid.withValues(alpha: .14)
                : colors.overlayInk.withValues(alpha: .04),
            border: Border.all(
              color: active
                  ? acid.withValues(alpha: .35)
                  : colors.overlayInk.withValues(alpha: .10),
            ),
            borderRadius: BorderRadius.circular(30),
          ),
          child: label(
            title,
            size: 11,
            color: active ? acid : muted,
            weight: FontWeight.w600,
          ),
        ),
      );
  Widget _action(
    String title,
    IconData icon,
    VoidCallback callback, {
    bool primary = false,
  }) => Container(
    decoration: decoration(selected: primary, radius: 16),
    child: TextButton(
      onPressed: callback,
      style: TextButton.styleFrom(
        foregroundColor: primary
            ? acid
            : Theme.of(context).colorScheme.onSurface,
        padding: const EdgeInsets.symmetric(vertical: 14),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
      ),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          ArenaGlyph(_glyphName(icon), size: 16),
          if (title.isNotEmpty) ...[
            const SizedBox(width: 8),
            label(title, weight: FontWeight.w700),
          ],
        ],
      ),
    ),
  );
  Widget _empty() => Column(
    children: [
      const SizedBox(height: 8),
      Container(
        constraints: const BoxConstraints(maxWidth: 320),
        decoration: decoration(radius: 16),
        child: Column(
          children: [
            _summary(
              'Статус:',
              client.state == 'offline'
                  ? 'Служба недоступна'
                  : client.pendingDesktopConnection
                  ? 'Есть запрос подключения'
                  : 'Не подключено',
            ),
            Divider(height: 1, color: colors.overlayInk.withValues(alpha: .06)),
            _summary(
              'Тип подключения:',
              client.settings['mode'] == 'tun'
                  ? 'TUN'
                  : 'SOCKS5 :${client.settings['proxyPort'] ?? 2080}',
            ),
          ],
        ),
      ),
      const SizedBox(height: 24),
      Icon(
        Icons.folder_open_outlined,
        size: 64,
        color: muted.withValues(alpha: .35),
      ),
      const SizedBox(height: 8),
      label('Нет серверов', size: 16, weight: FontWeight.w700),
      const SizedBox(height: 4),
      ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 260),
        child: Text(
          'Вставьте ссылку на провайдера или конфигурацию сервера',
          textAlign: TextAlign.center,
          style: TextStyle(fontSize: 12, height: 1.6, color: muted),
        ),
      ),
    ],
  );
  Widget _summary(String title, String value) => Padding(
    padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
    child: Row(
      children: [
        label(title, color: muted),
        const SizedBox(width: 12),
        Expanded(
          child: Text(
            value,
            textAlign: TextAlign.right,
            style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w600),
          ),
        ),
      ],
    ),
  );
  List<Widget> _metadata(Subscription subscription) {
    final announcement = providerAnnouncement(subscription.announceText);
    final total = subscription.total;
    final used = subscription.usedBytes;
    final showUsage = total != null && (total > 0 || used != null);
    final hasLinks =
        subscription.supportUrl != null || subscription.webpageUrl != null;
    return [
      if (subscription.expires != null || showUsage)
        Padding(
          padding: const EdgeInsets.only(top: 12),
          child: Wrap(
            alignment: WrapAlignment.spaceBetween,
            spacing: 12,
            runSpacing: 6,
            children: [
              if (subscription.expires != null)
                label(
                  subscription.expires!.isBefore(DateTime.now())
                      ? 'Срок истёк'
                      : 'Осталось ${subscription.expires!.difference(DateTime.now()).inDays + 1} дн.',
                ),
              if (showUsage)
                Text(
                  used == null
                      ? 'Лимит · ${arenaBytes(total)}'
                      : '${arenaBytes(used)} / ${arenaBytes(total)}',
                  style: TextStyle(
                    fontSize: 11,
                    fontFamily: 'ArenaMono',
                    color: muted,
                  ),
                ),
            ],
          ),
        ),
      if (used != null && total != null && total > 0)
        Padding(
          padding: const EdgeInsets.only(top: 6),
          child: LinearProgressIndicator(
            minHeight: 6,
            value: (used / total).clamp(0, 1),
            backgroundColor: colors.overlayInk.withValues(alpha: .08),
            borderRadius: BorderRadius.circular(10),
          ),
        ),
      if (announcement.isNotEmpty)
        Container(
          margin: const EdgeInsets.only(top: 12),
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
          decoration: BoxDecoration(
            color: const Color(0xffa855f7).withValues(alpha: .10),
            borderRadius: BorderRadius.circular(16),
            border: Border.all(
              color: const Color(0xffa855f7).withValues(alpha: .20),
            ),
          ),
          child: Text(
            announcement,
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              fontSize: 12,
              color: Theme.of(context).colorScheme.onSurface
                  .withValues(alpha: .9),
            ),
          ),
        ),
      if (subscription.error.isNotEmpty)
        Padding(
          padding: const EdgeInsets.only(top: 8),
          child: Text(
            subscription.error,
            style: TextStyle(
              color: Theme.of(context).colorScheme.error,
              fontSize: 12,
            ),
          ),
        ),
      if (subscription.declinedReply case final reply?)
        Padding(
          padding: const EdgeInsets.only(top: 6),
          child: Text(
            reply.summary,
            style: Theme.of(context).textTheme.bodySmall,
          ),
        ),
      if (hasLinks || subscription.lastUpdated != null)
        Padding(
          padding: const EdgeInsets.only(top: 12),
          child: Wrap(
            crossAxisAlignment: WrapCrossAlignment.center,
            spacing: 8,
            runSpacing: 6,
            children: [
              if (subscription.supportUrl != null)
                _supportLink(
                  'Поддержка',
                  'HelpCircle',
                  true,
                  subscription.supportUrl!,
                ),
              if (subscription.webpageUrl != null)
                _supportLink('Сайт', 'Globe', false, subscription.webpageUrl!),
              if (subscription.lastUpdated != null)
                Text(
                  'Серверы · ${client.profiles.where((p) => p.subscriptionId == subscription.id).length} · ${arenaDate(subscription.lastUpdated!)}',
                  style: TextStyle(
                    fontSize: 11,
                    fontFamily: 'ArenaMono',
                    color: colors.isDark ? muted.withValues(alpha: .65) : muted,
                  ),
                ),
              if (subscription.lastUpdated != null &&
                  !subscription.fullXray &&
                  hasSubscriptionLink(subscription))
                TextButton(
                  onPressed:
                      client.busy ||
                          client.updatingSubscriptions.contains(subscription.id)
                      ? null
                      : () => reviewSubscription(
                          context,
                          client,
                          subscription,
                          preferFullXray: true,
                        ),
                  child: const Text('Видны не все серверы?'),
                ),
            ],
          ),
        ),
    ];
  }

  Widget _supportLink(String title, String glyph, bool highlight, String url) =>
      InkWell(
        onTap: () => _openUrl(url),
        borderRadius: BorderRadius.circular(24),
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
          decoration: BoxDecoration(
            color: highlight
                ? acid.withValues(alpha: .10)
                : const Color(0xffa855f7).withValues(alpha: .15),
            border: Border.all(
              color: highlight
                  ? acid.withValues(alpha: .30)
                  : const Color(0xffa855f7).withValues(alpha: .30),
            ),
            borderRadius: BorderRadius.circular(24),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              ArenaGlyph(glyph, size: 14, color: highlight ? acid : muted),
              const SizedBox(width: 6),
              label(
                title,
                color: highlight
                    ? acid
                    : Theme.of(context).colorScheme.onSurface,
                weight: FontWeight.w600,
              ),
            ],
          ),
        ),
      );

  Widget _server(Profile profile, Map<Profile, int> numbers) {
    final isSelected =
        selected?.id == profile.id && !client.activeProfileMismatch;
    final uri = Uri.tryParse(profile.uri);
    final transport = switch (profile.protocol) {
      'HYSTERIA2' || 'WIREGUARD' => 'UDP',
      'VLESS' when profile.proxyCheckSupported && !profile.tcpProbeSupported =>
        'XHTTP · H3',
      _ => uri?.queryParameters['type'] ?? 'TCP',
    };
    final secure = uri?.queryParameters['security'] ?? '';
    final flow = (uri?.queryParameters['flow'] ?? '').contains('vision')
        ? 'VISION'
        : '';
    return Container(
      decoration: decoration(selected: isSelected, radius: 16),
      child: Material(
        color: Colors.transparent,
        child: InkWell(
          borderRadius: BorderRadius.circular(16),
          onTap: client.profileSelectionLocked || isSelected
              ? null
              : () => perform(
                  () => client.activateProfile(client.indexOf(profile)),
                ),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
            child: Row(
              children: [
                Container(
                  width: 40,
                  height: 40,
                  decoration: decoration(selected: isSelected, radius: 12),
                  child: Center(child: _flag(safeProfileTitle(profile))),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        numberedProfileTitle(profile, numbers),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          fontSize: 14,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                      const SizedBox(height: 4),
                      Wrap(
                        crossAxisAlignment: WrapCrossAlignment.center,
                        spacing: 6,
                        runSpacing: 4,
                        children: [
                          Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 6,
                              vertical: 2,
                            ),
                            decoration: BoxDecoration(
                              color: acid.withValues(alpha: .18),
                              borderRadius: BorderRadius.circular(6),
                            ),
                            child: label(
                              profile.protocol,
                              size: 10,
                              color: acid,
                              weight: FontWeight.w800,
                            ),
                          ),
                          label(
                            '· ${[transport, secure, flow].where((x) => x.isNotEmpty).join(' · ').toUpperCase()}',
                            size: 11,
                            color: muted,
                          ),
                        ],
                      ),
                    ],
                  ),
                ),
                if (profile.tcpProbeSupported && profile.latencyMs != null) ...[
                  const SizedBox(width: 8),
                  label('TCP ${profile.latencyMs} мс', size: 12, color: acid),
                ],
                SizedBox(
                  width: 32,
                  height: 32,
                  child: arenaLabeledIconButton(
                    label: 'Параметры сервера',
                    padding: EdgeInsets.zero,
                    icon: ArenaGlyph('MoreHorizontal', size: 18, color: muted),
                    onPressed: () => widget.onInspect(client.indexOf(profile)),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  void _openUrl(String url) {
    if (widget.onOpenUrl != null) {
      widget.onOpenUrl!(url);
    } else {
      perform(() async {
        await Clipboard.setData(ClipboardData(text: url));
        if (mounted) note('Ссылка скопирована');
      });
    }
  }

  Widget _flag(String name) {
    final normalized = name.toLowerCase();
    final country =
        normalized.contains('финлян') ||
            normalized.contains('finland') ||
            normalized.contains('🇫🇮')
        ? 'fi'
        : normalized.contains('герман') ||
              normalized.contains('germany') ||
              normalized.contains('🇩🇪')
        ? 'de'
        : normalized.contains('нидерланд') ||
              normalized.contains('netherlands') ||
              normalized.contains('🇳🇱')
        ? 'nl'
        : normalized.contains('швец') ||
              normalized.contains('sweden') ||
              normalized.contains('🇸🇪')
        ? 'se'
        : '';
    if (country.isEmpty) return ArenaGlyph('Globe', size: 20, color: muted);
    return ClipRRect(
      borderRadius: BorderRadius.circular(2),
      child: CustomPaint(
        size: const Size(22, 16),
        painter: _FlagPainter(country),
      ),
    );
  }

  Future<void> _clearStandalone(List<Profile> profiles) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Очистить мои серверы?'),
        scrollable: true,
        content: Text(
          'Будут удалены отдельно добавленные профили. Подписки сохранятся.'
          '${client.autoConnectRemovalNotice(null)}',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Отмена'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('Удалить'),
          ),
        ],
      ),
    );
    if (confirmed != true) return;
    await perform(() async {
      for (final profile in profiles) {
        final index = client.indexOf(profile);
        if (index >= 0) await client.remove(index);
      }
    });
  }

  Future<void> _providerSettings(Subscription subscription) async {
    final owner = client;
    bool editable() =>
        mounted &&
        client == owner &&
        !owner.busy &&
        !owner.updatingSubscriptions.contains(subscription.id) &&
        owner.subscriptions.contains(subscription);

    final summary = desktopSubscriptionSummary(subscription, client.profiles);
    final action = await showModalBottomSheet<_ProviderAction>(
      context: context,
      isScrollControlled: true,
      builder: (context) => SingleChildScrollView(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(
              subscriptionLabels(client.subscriptions)[subscription.id] ?? 'Подписка',
              style: const TextStyle(fontSize: 18, fontWeight: FontWeight.w700),
            ),
            if (summary.isNotEmpty) ...[
              const SizedBox(height: 8),
              Text(summary, style: Theme.of(context).textTheme.bodySmall),
            ],
            const SizedBox(height: 16),
            ListTile(
              contentPadding: EdgeInsets.zero,
              title: const Text('Пинг'),
              trailing: const Text('TCP'),
            ),
            ListenableBuilder(
              listenable: client,
              builder: (context, _) {
                return Wrap(
                  alignment: WrapAlignment.spaceBetween,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  spacing: 12,
                  children: [
                    Text(
                      subscription.autoUpdate
                          ? 'Интервал обновления'
                          : 'Интервал автообновления (выключено)',
                    ),
                    DropdownButton<int>(
                      value: subscription.intervalMinutes,
                      items: {
                        subscription.intervalMinutes,
                        ...subscriptionIntervalPresets,
                      }.map((value) => DropdownMenuItem(
                        value: value,
                        child: Text(subscriptionIntervalLabel(value)),
                      )).toList(),
                      onChanged: editable()
                          ? (value) {
                              if (value == null ||
                                  value == subscription.intervalMinutes ||
                                  !context.mounted ||
                                  !editable()) {
                                return;
                              }
                              Navigator.pop(context);
                              perform(
                                () => client.configureSubscription(
                                  subscription.id,
                                  intervalMinutes: value,
                                ),
                              );
                            }
                          : null,
                    ),
                  ],
                );
              },
            ),
            if (Uri.tryParse(subscription.url)?.scheme == 'https')
              ListenableBuilder(
                listenable: client,
                builder: (context, _) => ListTile(
                  contentPadding: EdgeInsets.zero,
                  leading: const Icon(Icons.fact_check_outlined, size: 18),
                  title: const Text('Проверить ответ подписки'),
                  enabled:
                      !client.busy &&
                      !client.updatingSubscriptions.contains(subscription.id) &&
                      client.subscriptions.contains(subscription),
                  onTap: () => Navigator.pop(context, _ProviderAction.review),
                ),
              ),
            if (hasSubscriptionLink(subscription))
              ListTile(
                contentPadding: EdgeInsets.zero,
                leading: const Icon(Icons.link, size: 18),
                title: const Text('Ссылка подписки'),
                onTap: () => Navigator.pop(context, _ProviderAction.link),
              ),
            SubscriptionRoutingTile(
              client: client,
              source: subscription,
              compact: true,
              onOpen: () => Navigator.pop(context, _ProviderAction.routing),
            ),
            if (subscription.approvedRouting != null)
              ListenableBuilder(
                listenable: client,
                builder: (context, _) => DesktopSourceApps(
                  client: client,
                  source: subscription,
                  onSaved: () {
                    if (context.mounted && ModalRoute.isCurrentOf(context) == true) {
                      Navigator.pop(context);
                    }
                  },
                ),
              ),
            ListTile(
              contentPadding: EdgeInsets.zero,
              leading: const Icon(Icons.settings_outlined, size: 18),
              title: const Text('Управление подпиской'),
              onTap: () {
                Navigator.pop(context);
                widget.onSubscriptions();
              },
            ),
            ListenableBuilder(
              listenable: client,
              builder: (context, _) => ListTile(
                contentPadding: EdgeInsets.zero,
                leading: const Icon(Icons.delete_outline, size: 20),
                title: const Text('Удалить подписку'),
                enabled: canDeleteDesktopSource(client, subscription),
                onTap: () => Navigator.pop(context, _ProviderAction.delete),
              ),
            ),
            const SizedBox(height: 12),
          ],
        ),
      ),
    );
    if (!mounted || action == null) return;
    switch (action) {
      case _ProviderAction.review:
        await reviewSubscription(context, client, subscription);
      case _ProviderAction.link:
        await showSubscriptionLink(context, client, subscription);
      case _ProviderAction.routing:
        await showSubscriptionRouting(context, client, subscription);
      case _ProviderAction.delete:
        await deleteDesktopSource(context, client, subscription);
    }
  }

  String _activeTitle(Profile? profile, Map<Profile, int> numbers) =>
      profile == null
      ? 'Ядро запущено'
      : numberedProfileTitle(profile, numbers);

  Widget _orb(Map<Profile, int> numbers) => Column(
    children: [
      if (client.supportsGuardJournal) ConnectionGuard(client: client),
      const SizedBox(height: 4),
      if (running) ...[
        ArenaTraffic(client: client),
        const SizedBox(height: 12),
      ],
      Semantics(
        container: true,
        button: true,
        enabled: !client.busy,
        label: running
            ? 'Отключить'
            : client.pendingDesktopConnection
            ? 'Отменить подключение'
            : selected == null
            ? 'Добавить сервер'
            : 'Подключить',
        child: ArenaOrb(
          running: running,
          verified: client.mode == 'tun' && client.verified,
          busy: client.busy,
          onPressed:
              selected == null && !running && !client.pendingDesktopConnection
              ? widget.onImport
              : () => perform(client.toggle),
        ),
      ),
      const SizedBox(height: 10),
      Text(
        client.busy
            ? 'Выполняется запрос…'
            : client.pendingDesktopConnection
            ? 'Отменить подключение'
            : running && client.activeProfileMismatch
            ? 'Активен другой профиль'
            : running
            ? _activeTitle(selected, numbers)
            : 'Нажмите для подключения',
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        textAlign: TextAlign.center,
        style: TextStyle(
          fontSize: 16,
          fontWeight: FontWeight.w600,
          letterSpacing: .4,
          color: running ? acid : Theme.of(context).colorScheme.onSurface,
        ),
      ),
      if (running) ...[
        const SizedBox(height: 12),
        Row(
          children: [
            OutlinedButton.icon(
              onPressed: client.busy
                  ? null
                  : () => perform(client.checkConnection),
              icon: const Icon(Icons.monitor_heart_outlined, size: 16),
              label: const Tooltip(
                message:
                    'Проверить HTTPS через активный сервер. '
                    'Результат виден одну минуту.',
                child: Text('Проверить'),
              ),
              style: OutlinedButton.styleFrom(
                foregroundColor: acid,
                padding: const EdgeInsets.symmetric(
                  horizontal: 16,
                  vertical: 8,
                ),
                textStyle: const TextStyle(
                  fontFamily: 'ArenaSans',
                  fontSize: 12,
                  fontWeight: FontWeight.w700,
                ),
              ),
            ),
            const SizedBox(width: 12),
            if (client.latencyMs != null)
              label('${client.latencyMs} мс', color: acid),
            const Spacer(),
            Flexible(
              child: label(
                client.verified ? 'Соединение проверено' : 'Ядро запущено',
                size: 11,
                color: muted,
              ),
            ),
          ],
        ),
      ],
      const SizedBox(height: 8),
    ],
  );
}

String _glyphName(IconData icon) => switch (icon) {
  Icons.refresh => 'RefreshCw',
  Icons.bolt => 'Zap',
  Icons.settings_outlined => 'Settings',
  Icons.delete_outline => 'Trash2',
  Icons.swap_vert => 'ArrowDownUp',
  Icons.add => 'Plus',
  Icons.content_paste_outlined => 'ClipboardPaste',
  Icons.qr_code_scanner => 'ScanLine',
  _ => 'Globe',
};

class _FlagPainter extends CustomPainter {
  const _FlagPainter(this.country);
  final String country;
  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint();
    if (country == 'fi' || country == 'se') {
      paint.color = country == 'fi' ? Colors.white : const Color(0xff006aa7);
      canvas.drawRect(Offset.zero & size, paint);
      paint.color = country == 'fi'
          ? const Color(0xff003580)
          : const Color(0xfffecc00);
      canvas.drawRect(
        Rect.fromLTWH(size.width * .30, 0, size.width * .18, size.height),
        paint,
      );
      canvas.drawRect(
        Rect.fromLTWH(0, size.height * .40, size.width, size.height * .20),
        paint,
      );
    } else {
      final colors = country == 'de'
          ? [
              const Color(0xff101010),
              const Color(0xffdd0000),
              const Color(0xffffce00),
            ]
          : [const Color(0xffae1c28), Colors.white, const Color(0xff21468b)];
      for (var i = 0; i < 3; i++) {
        paint.color = colors[i];
        canvas.drawRect(
          Rect.fromLTWH(0, i * size.height / 3, size.width, size.height / 3),
          paint,
        );
      }
    }
  }

  @override
  bool shouldRepaint(_FlagPainter oldDelegate) =>
      oldDelegate.country != country;
}
