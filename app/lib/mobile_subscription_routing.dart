import 'package:flutter/foundation.dart' show mapEquals;
import 'package:flutter/material.dart';

import 'client.dart';
import 'route_profiles.dart';
import 'route_rules.dart';
import 'subscription_agent.dart';

typedef _Geo = (String, String);

Set<_Geo> _bases(RouteProfile? profile) => {
  if (profile != null)
    for (final rule in profile.rules)
      if (rule['type'] == 'geoip' || rule['type'] == 'geosite')
        (rule['type']!, rule['value']!),
};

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
  _GeoStatus(VelumClient client, Subscription source)
    : catalog = client.routeCatalog,
      loading = client.preparingSubscriptionGeo(source.id),
      bases = {
        ..._bases(source.approvedRouting),
        ..._bases(source.suggestedRouting),
      };

  final RouteCatalog catalog;
  final Set<_Geo> bases;
  final bool loading;
  bool installed(_Geo item) => catalog[item.$1]?.contains(item.$2) ?? false;
  late final int ready = bases.where(installed).length;
  String get label =>
      '${loading ? 'Загрузка геобаз' : 'Геобаз готово'} · $ready из ${bases.length}';
}

class SubscriptionRoutingTile extends StatelessWidget {
  const SubscriptionRoutingTile({
    super.key,
    required this.client,
    required this.source,
  });

  final VelumClient client;
  final Subscription source;

  @override
  Widget build(BuildContext context) {
    final saved = source.approvedRouting != null;
    if (!saved &&
        !source.unsupportedRouting &&
        source.suggestedRouting == null) {
      return const SizedBox.shrink();
    }
    return ListenableBuilder(
      listenable: client,
      builder: (context, _) {
        final geo = _GeoStatus(client, source);
        final status = [
          if (source.unsupportedRouting)
            'Новые правила не поддерживаются'
          else if (_newVersion(source))
            saved ? 'Доступна новая версия' : 'Нужно ваше согласие',
          if (saved) 'Сохранены правила подписки',
          if (geo.bases.isNotEmpty) geo.label,
        ];
        return ListTile(
          contentPadding: EdgeInsets.zero,
          leading: Icon(
            Icons.alt_route_rounded,
            color: Theme.of(context).colorScheme.primary,
          ),
          title: const Text('Правила подписки'),
          subtitle: Text(status.join('\n')),
          trailing: const Icon(Icons.chevron_right),
          onTap: () => showSubscriptionRouting(context, client, source),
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
      (client.state == 'disconnected' || client.state == 'error');
  bool saving = false;
  bool retrying = false;
  String? feedback;

  bool canAccept(_GeoStatus geo) =>
      _newVersion(source) &&
      _bases(source.suggestedRouting).every(geo.installed);

  Future<void> save(bool enabled) async {
    if (saving ||
        !available ||
        !editable ||
        ModalRoute.isCurrentOf(context) != true) {
      return;
    }
    if (enabled && !canAccept(_GeoStatus(client, source))) return;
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

  Widget summary(RouteProfile profile, String title, _GeoStatus geo) {
    final theme = Theme.of(context);
    final counts = <String, int>{};
    for (final row in profile.rules) {
      counts.update(row['action']!, (n) => n + 1, ifAbsent: () => 1);
    }
    final missing = _bases(profile)
        .where((item) => !geo.installed(item))
        .length;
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
          if (missing > 0) Text('Не хватает геобаз · $missing'),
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
            child: Text('Все правила · ${profile.rules.length}'),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: client,
    builder: (context, _) {
      final geo = _GeoStatus(client, source);
      final saved = source.approvedRouting;
      final proposal = _newVersion(source);
      final loading = geo.loading || retrying;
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
              if (source.unsupportedRouting)
                const Text(
                  'Velum не поддерживает часть новых правил. Применить их нельзя.',
                )
              else if (source.suggestedRouting == null)
                const Text('В последнем обновлении нет правил.'),
              if (saved != null || proposal) ...[
                const Text(
                  'Только для серверов этой подписки. Правила заменят общий профиль и его прямые исключения. Исключения приложений Android сохранятся. DNS провайдера не импортируется.',
                ),
                if (saved != null &&
                    (proposal || source.suggestedRouting == null))
                  const Text(
                    'Новые правила вступят в силу только с вашего согласия. Пока действует принятая версия.',
                  ),
                if (saved != null) summary(saved, 'Принятая версия', geo),
                if (proposal)
                  summary(
                    source.suggestedRouting!,
                    saved == null ? 'Предложение провайдера' : 'Новая версия',
                    geo,
                  ),
                const SizedBox(height: 12),
                if (geo.bases.isNotEmpty) ...[
                  Text(geo.label),
                  if (loading)
                    const LinearProgressIndicator()
                  else if (geo.ready < geo.bases.length) ...[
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
                ],
                if (!editable)
                  const Text(
                    'Чтобы изменить правила, отключите VPN и дождитесь завершения обновления.',
                  ),
                if (feedback != null)
                  Semantics(liveRegion: true, child: Text(feedback!)),
                if (proposal)
                  FilledButton(
                    onPressed: editable && canAccept(geo)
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
