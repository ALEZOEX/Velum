import 'package:flutter/foundation.dart' show mapEquals;
import 'package:flutter/material.dart';

import 'client.dart';
import 'desktop_source_apps.dart';
import 'mobile_app_scope.dart';
import 'route_profiles.dart';
import 'route_rules.dart';
import 'source_app_policy.dart';
import 'subscription_agent.dart';

typedef _Geo = (String, String);

bool _newVersion(Subscription source) {
  final next = source.suggestedRouting?.rules;
  final saved = source.approvedRouting?.rules;
  return !source.unsupportedRouting &&
      next != null &&
      (saved == null ||
          next.length != saved.length ||
          next.indexed.any((row) => !mapEquals(row.$2, saved[row.$1])));
}

class _GeoStatus {
  _GeoStatus(RouteCatalog catalog, Iterable<dynamic> rules) {
    final bases = <_Geo>{
      for (final rule in rules)
        if (rule case {'type': String type, 'value': String value})
          if (type == 'geoip' || type == 'geosite') (type, value),
    };
    total = bases.length;
    ready = bases
        .where((item) => catalog[item.$1]?.contains(item.$2) ?? false)
        .length;
  }

  late final int total, ready;
  int get missing => total - ready;
  String get label =>
      total == 0 ? 'Геобазы не нужны' : 'Геобаз готово · $ready из $total';
}

class _RoutingStatus {
  _RoutingStatus(VelumClient client, Subscription source) {
    final catalog = client.routeCatalog;
    final approved = source.approvedRouting;
    final settings = client.settings;
    // In selected-app mode only provider blocks survive the local override.
    onlyApps = client.androidVpn
        ? source.androidApps.only
        : source.sourceApps.mode == SourceAppMode.only;
    final activeRules = onlyApps
        ? approved?.rules.where((rule) => rule['action'] == 'block')
        : approved?.rules;
    selected = _GeoStatus(
      catalog,
      activeRules ??
          (settings['routeMode'] == 'rules'
              ? settings['rules'] as List
              : const []),
    );
    proposal = _newVersion(source)
        ? _GeoStatus(catalog, source.suggestedRouting!.rules)
        : null;
    selection = approved == null
        ? 'Выбран общий профиль'
        : 'Выбрана одобренная вами версия';
  }

  late final bool onlyApps;
  late final _GeoStatus selected;
  late final _GeoStatus? proposal;
  late final String selection;

  bool get canAccept => proposal?.missing == 0;
}

class SubscriptionRoutingTile extends StatelessWidget {
  const SubscriptionRoutingTile({
    super.key,
    required this.client,
    required this.source,
    this.compact = false,
    this.onOpen,
    this.showNextStep = false,
  });

  final VelumClient client;
  final Subscription source;
  final bool compact;
  final VoidCallback? onOpen;
  final bool showNextStep;

  String _nextStep(_RoutingStatus status) {
    final saved = source.approvedRouting != null;
    if (status.proposal case final proposal?) {
      final action = saved ? 'Принять новую версию' : 'Принять правила';
      final direct = source.suggestedRouting!.rules.any(
        (rule) => rule['action'] == 'direct',
      );
      return [
        if (proposal.missing > 0)
          'Откройте правила и завершите загрузку недостающих геобаз.'
        else
          'Откройте правила для проверки.',
        if (direct) 'Часть трафика может идти в обход VPN.',
        'Если согласны, нажмите «$action».',
      ].join(' ');
    }
    if (saved && status.selected.missing > 0) {
      return 'Откройте правила и проверьте загрузку геобаз перед подключением.';
    }
    if (saved) {
      return 'Выбор сохранён для следующего подключения. Откройте правила для проверки.';
    }
    return 'Откройте правила, чтобы узнать причину.';
  }

  @override
  Widget build(BuildContext context) {
    final saved = source.approvedRouting != null;
    final noProposal = !source.unsupportedRouting &&
        source.suggestedRouting == null;
    final skipped = noProposal ? source.routingNotice : null;
    if (!saved && noProposal) {
      return skipped == null ? const SizedBox.shrink() : Text(skipped);
    }
    return ListenableBuilder(
      listenable: client,
      builder: (context, _) {
        final status = _RoutingStatus(client, source);
        final lines = [
          status.selection,
          if (saved) 'Сохранены правила подписки',
          if (saved && client.androidVpn && source.androidApps.custom)
            _androidSummary(source),
          status.selected.label,
          ?skipped,
          if (source.unsupportedRouting)
            'Новые правила не поддерживаются'
          else if (status.proposal case final proposal?) ...[
            saved ? 'Доступна новая версия' : 'Нужно ваше согласие',
            'Предложение провайдера',
            proposal.label,
          ],
          if (showNextStep) _nextStep(status),
        ];
        // The confirmation and the saved status refer to the same decision.
        // Leave proposals, failures and missing sets fully visible.
        final approved =
            compact &&
            skipped == null &&
            saved &&
            !source.unsupportedRouting &&
            status.selected.missing == 0 &&
            status.proposal == null;
        final description = lines.join('\n');
        return ListTile(
          dense: approved,
          minTileHeight: approved ? 54 : null,
          contentPadding: EdgeInsets.zero,
          leading: Icon(
            Icons.alt_route_rounded,
            color: Theme.of(context).colorScheme.primary,
          ),
          title: const Text('Правила подписки'),
          subtitle: Text(
            approved
                ? [
                    'Одобрены · ${status.selected.label}',
                    if (client.androidVpn && source.androidApps.custom)
                      _androidSummary(source),
                  ].join('\n')
                : description,
            semanticsLabel: description,
          ),
          trailing: const Icon(Icons.chevron_right),
          onTap: onOpen ?? () => showSubscriptionRouting(context, client, source),
        );
      },
    );
  }
}

Future<void> showSubscriptionRouting(
  BuildContext context,
  VelumClient client,
  Subscription source,
) =>
    showDialog<void>(context: context, builder: (_) => _Review(client, source));

const _changed = Text('Подписка изменилась. Откройте правила заново.');

String _androidSummary(Subscription source) {
  final selection = source.androidApps;
  final count = selection.identities.length;
  return switch (selection.mode) {
    'except' => 'Напрямую · вне VPN $count',
    'only' => 'Выбранные · через VPN $count',
    _ => 'Обход · общий выбор приложений Android',
  };
}

class _Review extends StatefulWidget {
  const _Review(this.client, this.source);
  final VelumClient client;
  final Subscription source;

  @override
  State<_Review> createState() => _ReviewState();
}

class _ReviewState extends State<_Review> {
  VelumClient get client => widget.client;
  Subscription get source => widget.source;
  bool get available => client.subscriptions.contains(source);
  bool get editable =>
      !client.busy &&
      !client.updatingSubscriptions.contains(source.id) &&
      client.canChangeSourcePolicy;
  bool saving = false;
  bool retrying = false;
  String? feedback;
  bool choosingApps = false;

  Future<void> editAndroidApps() async {
    if (choosingApps || saving || !available || !editable || !client.androidVpn ||
        ModalRoute.isCurrentOf(context) != true) {
      return;
    }
    choosingApps = true;
    final approvedSource = source;
    final apps = approvedSource.androidApps;
    try {
      final saved = await Navigator.of(context).push<bool>(
        MaterialPageRoute(
          builder: (_) => MobileAppScope.forSubscription(
            initialMode: apps.mode,
            initialIdentities: apps.identities,
            onSave: (mode, ids) =>
                client.setAndroidSourceApps(approvedSource, mode, ids),
          ),
        ),
      );
      if (saved == true && mounted && ModalRoute.isCurrentOf(context) == true) {
        Navigator.pop(context);
      }
    } finally {
      choosingApps = false;
    }
  }

  Future<void> save(bool enabled) async {
    if (saving ||
        !available ||
        !editable ||
        ModalRoute.isCurrentOf(context) != true) {
      return;
    }
    if (enabled &&
        (!client.supportsSubscriptionRouting ||
            !_RoutingStatus(client, source).canAccept)) {
      return;
    }
    setState(() {
      saving = true;
      feedback = null;
    });
    try {
      await client.setSubscriptionRouting(source, enabled: enabled);
    } catch (_) {
      if (mounted) {
        setState(() {
          saving = false;
          feedback = 'Не удалось сохранить выбор. Попробуйте ещё раз.';
        });
      }
      return;
    }
    if (mounted && ModalRoute.isCurrentOf(context) == true) {
      Navigator.pop(context);
    }
  }

  Future<void> retry() async {
    if (saving ||
        retrying ||
        !available ||
        client.preparingSubscriptionGeo(source.id)) {
      return;
    }
    setState(() {
      retrying = true;
      feedback = null;
    });
    try {
      await client.prepareSubscriptionGeo(source);
    } catch (_) {
      feedback = 'Не удалось загрузить геобазы.';
    } finally {
      if (mounted) setState(() => retrying = false);
    }
  }

  Future<void> rules(RouteProfile profile, String title) => showDialog<void>(
    context: context,
    builder: (context) => Dialog(
      insetPadding: const EdgeInsets.all(16),
      child: ListenableBuilder(
        listenable: client,
        builder: (context, _) => Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Flexible(
              child: !available
                  ? _changed
                  : ListView.separated(
                      shrinkWrap: true,
                      padding: const EdgeInsets.all(16),
                      itemCount: profile.rules.length + 1,
                      separatorBuilder: (_, _) => const Divider(),
                      itemBuilder: (context, i) {
                        final text = Theme.of(context).textTheme;
                        if (i == 0) return Text(title, style: text.titleMedium);
                        final rule = profile.rules[i - 1];
                        return Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              '$i. ${routeTypes[rule['type']]} · ${routeActions[rule['action']]}',
                              style: text.labelLarge,
                            ),
                            Text(
                              rule['value']!,
                              textDirection: TextDirection.ltr,
                            ),
                          ],
                        );
                      },
                    ),
            ),
            TextButton(
              onPressed: () => Navigator.pop(context),
              child: const Text('Назад'),
            ),
          ],
        ),
      ),
    ),
  );

  Widget summary(
    RouteProfile profile,
    String title,
    _GeoStatus? geo, {
    bool withApps = false,
  }) {
    final theme = Theme.of(context);
    final counts = <String, int>{};
    for (final row in profile.rules) {
      counts.update(row['action']!, (n) => n + 1, ifAbsent: () => 1);
    }
    return Container(
      margin: const EdgeInsets.only(top: 12),
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(16),
        color: theme.colorScheme.surfaceContainerHighest,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(title, style: theme.textTheme.titleSmall),
          Text(
            [
              for (final entry in counts.entries)
                '${routeActions[entry.key]} · ${entry.value}',
            ].join('\n'),
          ),
          if (geo != null) ...[
            Text(geo.label),
            if (geo.total == 0)
              const Text(
                'В этих правилах нет GeoIP и GeoSite, поэтому для них Velum ничего не скачивает.',
              ),
            if (geo.missing > 0) Text('Не хватает геобаз · ${geo.missing}'),
          ],
          if (counts.containsKey('direct'))
            Padding(
              padding: const EdgeInsets.only(top: 8),
              child: Text(
                'При прямом выходе трафик и DNS-запросы могут идти в обход VPN и раскрыть ваш IP.',
                style: TextStyle(color: theme.colorScheme.error),
              ),
            ),
          TextButton(
            onPressed: saving ? null : () => rules(profile, title),
            child: Text(
              withApps
                  ? 'Итоговые правила · ${profile.rules.length}'
                  : 'Все правила · ${profile.rules.length}',
            ),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: client,
    builder: (context, _) {
      final status = _RoutingStatus(client, source);
      final saved = source.approvedRouting;
      final effective = saved == null
          ? null
          : client.androidVpn
          ? (source.androidApps.only ? source.androidApps.effective(saved) : null)
          : source.sourceApps.mode != SourceAppMode.provider
          ? effectiveSourceRouting(saved, source.sourceApps)
          : null;
      final proposal = status.proposal;
      final loading = client.preparingSubscriptionGeo(source.id) || retrying;
      // The subscription queue does not install bases for the general profile.
      final missing =
          (saved != null && status.selected.missing > 0) ||
          (proposal != null && proposal.missing > 0);
      final error = client.subscriptionGeoError(source.id);
      final confirmDownload =
          error == 'Для большого набора подтвердите загрузку.';
      return AlertDialog(
        insetPadding: const EdgeInsets.all(12),
        scrollable: true,
        title: const Text('Правила подписки'),
        content: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (saving)
              const Text('Сохраняем выбор…')
            else if (!available)
              _changed
            else ...[
              if (source.title.isNotEmpty &&
                  !sensitiveSubscriptionText(source.title))
                Text(
                  source.title,
                  style: Theme.of(context).textTheme.titleMedium,
                ),
              Text(
                status.selection,
                style: Theme.of(context).textTheme.titleSmall,
              ),
              if (saved == null) Text(status.selected.label),
              if (source.routingNotice case final notice?) Text(notice),
              if (source.unsupportedRouting)
                const Text(
                  'Velum не поддерживает часть новых правил. Применить их нельзя.',
                )
              else if (source.suggestedRouting == null)
                const Text('В последнем обновлении нет правил.'),
              if (saved != null || proposal != null) ...[
                const Text(
                  'Правила подписки заменят общий профиль и его прямые исключения только для её серверов. DNS провайдера не импортируется.',
                ),
                if (client.androidVpn && source.androidApps.custom)
                  const Text(
                    'Для этой подписки задан свой список приложений. '
                    'За пределами VPN правила и DNS Velum не действуют.',
                  )
                else if (client.androidVpn)
                  const Text('Исключения приложений Android сохранятся.')
                else if (client.settings['mode'] == 'proxy')
                  const Text(
                    'Через локальный прокси идёт трафик только тех программ, которые настроены на этот прокси. Системные исключения сохранятся.',
                  ),
                if (saved != null && proposal != null)
                  const Text('Новая версия требует вашего согласия.'),
                if (saved != null) ...[
                  if (client.androidVpn)
                    ListTile(
                      contentPadding: EdgeInsets.zero,
                      title: const Text('Приложения для этой подписки'),
                      subtitle: Text(
                        editable
                            ? _androidSummary(source)
                            : '${_androidSummary(source)}\nОтключите VPN и дождитесь завершения операции.',
                      ),
                      trailing: const Icon(Icons.chevron_right),
                      onTap: editable && !saving ? editAndroidApps : null,
                    ),
                  if (effective != null)
                    summary(
                      effective,
                      'Правила с учётом приложений',
                      status.selected,
                      withApps: true,
                    ),
                  summary(
                    saved,
                    'Принятая версия',
                    status.onlyApps ? null : status.selected,
                  ),
                  DesktopSourceApps(
                    client: client,
                    source: source,
                    onSaved: () {
                      if (mounted && ModalRoute.isCurrentOf(this.context) == true) {
                        Navigator.pop(this.context);
                      }
                    },
                  ),
                  if (client.androidVpn
                      ? source.androidApps.custom
                      : source.sourceApps.mode != SourceAppMode.provider)
                    const Text(
                      'При замене правил или возврате к общему профилю локальный выбор приложений сбросится.',
                    ),
                ],
                if (proposal != null)
                  summary(
                    source.suggestedRouting!,
                    saved == null ? 'Предложение провайдера' : 'Новая версия',
                    proposal,
                  ),
                const SizedBox(height: 12),
                if (!client.supportsSubscriptionRouting)
                  const Text(
                    'Для применения правил подписки нужна обновлённая служба Velum. Проверьте её версию и подключение.',
                  )
                else if (loading) ...[
                  const Text('Загрузка геобаз'),
                  const LinearProgressIndicator(),
                ] else if (missing) ...[
                  if (error.isNotEmpty)
                    Text(
                      sensitiveSubscriptionText(error)
                          ? 'Не удалось подготовить геобазы.'
                          : error,
                    ),
                  OutlinedButton(
                    onPressed: retry,
                    child: Text(
                      confirmDownload
                          ? 'Подтвердить загрузку'
                          : 'Повторить загрузку',
                    ),
                  ),
                ],
                if (!editable)
                  Text(
                    client.androidVpn
                        ? 'Чтобы изменить правила, отключите VPN и дождитесь завершения обновления.'
                        : 'Чтобы изменить правила, отключитесь и дождитесь завершения обновления.',
                  ),

                if (feedback != null)
                  Semantics(liveRegion: true, child: Text(feedback!)),
                if (proposal != null)
                  FilledButton(
                    onPressed:
                        editable &&
                            client.supportsSubscriptionRouting &&
                            status.canAccept
                        ? () => save(true)
                        : null,
                    child: Text(
                      saved == null
                          ? 'Принять правила'
                          : 'Принять новую версию',
                    ),
                  ),
                if (saved != null)
                  OutlinedButton(
                    onPressed: editable ? () => save(false) : null,
                    child: const Text('Вернуть общий профиль'),
                  ),
              ],
            ],
          ],
        ),
        actions: [
          TextButton(
            onPressed: saving ? null : () => Navigator.pop(context),
            child: const Text('Закрыть'),
          ),
        ],
      );
    },
  );
}
