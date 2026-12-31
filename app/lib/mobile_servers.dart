import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show Clipboard, ClipboardData;

import 'arena_icons.dart';
import 'arena_orb.dart';
import 'client.dart';
import 'mobile_actions.dart';
import 'mobile_auto_check.dart';
import 'mobile_probes.dart';
import 'mobile_profile_qr.dart';
import 'mobile_profile_info.dart';
import 'mobile_server_copy.dart';
import 'mobile_source_labels.dart';
import 'mobile_subscription_interval.dart';
import 'mobile_subscription_link.dart';
import 'mobile_subscription_routing.dart';
import 'server_transport.dart';
import 'subscription_agent.dart';
import 'subscription_metadata.dart' show providerAnnouncement;
import 'subscription_privacy.dart' show profileFileTooLargeMessage;
import 'subscription_review_dialog.dart';
import 'xray_subscription.dart' show safeXrayFailure;

typedef _Connection = ({String? protocol, String? transport});

const _anyConnection = (protocol: null, transport: null);

enum _Removal { once, hide }

({Map<String, int> counts, Set<String> vless}) _sourceStats(
  VelumClient client,
) {
  final counts = {for (final sub in client.subscriptions) sub.id: 0};
  final vless = <String>{};
  for (final profile in client.profiles) {
    final id = profile.subscriptionId;
    if (id == null || !counts.containsKey(id)) continue;
    counts[id] = counts[id]! + 1;
    if (profile.uri.startsWith('vless://')) vless.add(id);
  }
  return (counts: counts, vless: vless);
}

enum _SourcePage { servers, subscription }

// Both directions leave the caller mounted. Only an explicit selection or
// import should unwind the stack and hand control back to the home screen.
Future<bool?> _openSourcePage(
  BuildContext context,
  VelumClient client,
  String id,
  _SourcePage page, {
  bool fromSubscriptions = false,
}) {
  FocusScope.of(context).unfocus();
  return Navigator.of(context).push<bool>(
    MaterialPageRoute(
      builder: (context) {
        void selected() {
          if (ModalRoute.of(context)?.isCurrent == true) {
            Navigator.pop(context, true);
          }
        }

        void onImport() => Navigator.pop(context, false);

        return Scaffold(
          appBar: AppBar(
            title: Text(page == _SourcePage.servers ? 'Серверы' : 'Подписка'),
          ),
          body: SafeArea(
            child: ListenableBuilder(
              listenable: client,
              builder: (_, _) => switch (page) {
                _SourcePage.servers => MobileServers(
                  client: client,
                  initialSubscriptionId: id,
                  onSelected: selected,
                  onImport: onImport,
                ),
                _SourcePage.subscription => MobileSubscriptions(
                  client: client,
                  sourceId: id,
                  fromSubscriptions: fromSubscriptions,
                  onSelected: selected,
                  onImport: onImport,
                ),
              },
            ),
          ),
        );
      },
    ),
  );
}

/// Open the exact source, including when several providers use the same name.
Future<bool?> openMobileSubscription(
  BuildContext context,
  VelumClient client,
  String id,
) => _openSourcePage(context, client, id, _SourcePage.subscription);

class MobileServers extends StatefulWidget {
  const MobileServers({
    super.key,
    required this.client,
    required this.onSelected,
    required this.onImport,
    this.emptyActions,
    this.initialSubscriptionId,
    this.initialTabSourceId,
    this.connect,
    this.quickPick = false,
  }) : assert(
         initialTabSourceId == null ||
             (initialSubscriptionId == null && !quickPick),
       );
  final VelumClient client;
  final VoidCallback onSelected;
  final VoidCallback onImport;
  final Widget? emptyActions;
  final String? initialSubscriptionId;
  // A fresh tab opened from Home can start filtered but remains a tab.
  // The separate subscription picker has its own search and back stack.
  final String? initialTabSourceId;
  final MobileTcpConnect? connect;
  final bool quickPick;

  @override
  State<MobileServers> createState() => _MobileServersState();
}

class _MobileServersState extends State<MobileServers>
    with _SubscriptionActions<MobileServers> {
  @override
  VelumClient get client => widget.client;
  late MobileProbes probes;
  late final AppLifecycleListener lifecycle;
  final search = TextEditingController();
  final scroll = ScrollController();
  final searchIndex = Expando<String>();
  final connections = Expando<_Connection>();
  _Connection filter = _anyConnection;
  String query = '';
  double searchOrigin = 0;
  bool favorites = false;
  bool choosing = false;
  Subscription? autoSource;
  MobileAutoCheck? autoRequest;
  bool asking = false;
  String sort = 'name';
  String? subscriptionId;

  // A source picker is a fresh route on each visit. Keep its last successful
  // search in memory only, scoped to the exact selected profile.
  static final _sourceView = Expando<({String query, String sort})>();

  // Switching tabs unmounts the list. Keep filters within the home route
  // and separate from quick picks and individual subscription routes.
  ObjectKey? get tabKey =>
      widget.quickPick || widget.initialSubscriptionId != null
      ? null
      : ObjectKey(client);

  static const sortOptions = {
    'name': 'По имени',
    'original': 'Исходный порядок',
    'protocol': 'По протоколу',
    'source': 'По источнику',
    'tcp': 'По задержке TCP',
  };

  @override
  void initState() {
    super.initState();
    subscriptionId = widget.initialSubscriptionId ?? widget.initialTabSourceId;
    if (tabKey case final key?) {
      final saved = PageStorage.maybeOf(context)
          ?.readState(context, identifier: key);
      if (saved case (
        query: String text,
        searchOrigin: double offset,
        sort: String order,
        filter: _Connection connectionFilter,
        favorites: bool starred,
        subscriptionId: String? source,
      )) {
        search.text = query = text;
        searchOrigin = offset;
        sort = order;
        filter = connectionFilter;
        favorites = starred;
        subscriptionId = source;
      }
    }
    if (widget.initialSubscriptionId != null &&
        client.subscriptions.any((sub) => sub.id == subscriptionId) &&
        !client.activeProfileMismatch) {
      final selected = client.profiles.elementAtOrNull(client.selected);
      if (selected != null && selected.subscriptionId == subscriptionId) {
        final view = _sourceView[selected];
        if (view != null) {
          search.text = query = view.query;
          sort = view.sort;
        }
      }
    }
    probes = MobileProbes(client, connect: widget.connect)..addListener(update);
    lifecycle = AppLifecycleListener(
      onInactive: () {
        cancelAuto();
        probes.cancel();
      },
    );
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (ModalRoute.isCurrentOf(context) == false) cancelAuto();
  }

  @override
  void didUpdateWidget(MobileServers oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(client, oldWidget.client)) {
      _order = null;
      autoRequest?.cancel();
      autoSource = null;
      autoRequest = null;
      probes
        ..removeListener(update)
        ..dispose();
      probes = MobileProbes(client, connect: widget.connect)
        ..addListener(update);
    }
  }

  void update() {
    // The TCP order stays frozen until the batch ends. Rebuild the filtered
    // list at start and finish, leaving intermediate results to visible rows.
    if (!probes.running || probes.completed == 0) setState(() {});
  }

  Widget probeProgress(Widget Function() build) {
    if (!probes.running) return build();
    return ListenableBuilder(listenable: probes, builder: (_, _) => build());
  }

  void changeSearch(String text) {
    if (query.isEmpty && text.isNotEmpty && scroll.hasClients) {
      searchOrigin = scroll.offset;
    }
    changeView(() => query = text, searching: true);
  }

  void changeView(VoidCallback change, {bool searching = false}) {
    // A different sort or filter invalidates the position before the search.
    if (!searching) searchOrigin = 0;
    cancelAuto();
    setState(change);
    if (tabKey case final key?) {
      PageStorage.maybeOf(context)?.writeState(context, (
        query: query,
        searchOrigin: query.isEmpty ? 0.0 : searchOrigin,
        sort: sort,
        filter: filter,
        favorites: favorites,
        subscriptionId: subscriptionId,
      ), identifier: key);
    }
    final target = query.isEmpty ? searchOrigin : 0.0;
    if (scroll.hasClients && scroll.offset != target) scroll.jumpTo(target);
  }

  // Keep the search and its scope intact even when they exclude the
  // selected profile. Previewing it must never activate a server.
  Widget listNavigation(Profile? current) => ListenableBuilder(
    listenable: scroll,
    builder: (context, _) {
      final toTop = scroll.hasClients && scroll.offset > 0;
      if (!toTop && current == null) return const SizedBox.shrink();
      return SizedBox.square(
        dimension: 48,
        child: IconButton(
          tooltip: toTop ? 'К началу списка' : 'Текущий сервер',
          icon: Icon(toTop ? Icons.vertical_align_top : Icons.my_location),
          onPressed: () {
            FocusScope.of(context).unfocus();
            if (toTop) {
              scroll.jumpTo(0);
            } else {
              showProfileInfo(context, current!);
            }
          },
        ),
      );
    },
  );

  void clearFilters() {
    search.clear();
    query = '';
    filter = _anyConnection;
    favorites = false;
  }

  _Connection connection(Profile profile) => connections[profile] ??= (
    protocol: profile.protocol,
    transport: serverTransport(profile).name,
  );

  bool matches(Profile profile, _Connection selection) {
    final info = connection(profile);
    return (selection.protocol == null ||
            selection.protocol == info.protocol) &&
        (selection.transport == null || selection.transport == info.transport);
  }

  Future<void> filterConnections(List<Profile> candidates) async {
    FocusScope.of(context).unfocus();
    var protocol = filter.protocol;
    var transport = filter.transport;
    final options = candidates.map(connection).toSet();
    final protocols = {
      for (final item in options) item.protocol!,
      ?protocol,
    }.toList()..sort();
    final transports = {
      for (final item in options) item.transport!,
      ?transport,
    }.toList()..sort();
    final result = await showModalBottomSheet<_Connection>(
      context: context,
      useSafeArea: true,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (context) => StatefulBuilder(
        builder: (context, update) {
          final draft = (protocol: protocol, transport: transport);
          final count = candidates.where((p) => matches(p, draft)).length;
          Widget choices(
            String title,
            List<String> values,
            String? active,
            ValueChanged<String?> select,
          ) => Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(title, style: Theme.of(context).textTheme.titleMedium),
              Wrap(
                spacing: 8,
                children: [
                  for (final value in values)
                    ChoiceChip(
                      label: Text(value),
                      selected: value == active,
                      onSelected: (on) =>
                          update(() => select(on ? value : null)),
                    ),
                ],
              ),
              const SizedBox(height: 12),
            ],
          );
          return SafeArea(
            child: SingleChildScrollView(
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  choices(
                    'Транспорт',
                    transports,
                    transport,
                    (v) => transport = v,
                  ),
                  choices('Протокол', protocols, protocol, (v) => protocol = v),
                  FilledButton(
                    onPressed: count == 0
                        ? null
                        : () => Navigator.pop(context, draft),
                    child: Text('Показать · $count'),
                  ),
                  TextButton(
                    onPressed: () => Navigator.pop(context, _anyConnection),
                    child: const Text('Все протоколы и транспорты'),
                  ),
                ],
              ),
            ),
          );
        },
      ),
    );
    if (mounted && result != null) changeView(() => filter = result);
  }

  @override
  void dispose() {
    probes.removeListener(update);
    autoRequest?.cancel();
    search.dispose();
    scroll.dispose();
    lifecycle.dispose();
    probes.dispose();
    super.dispose();
  }

  Widget _sourceLabel(String title, String count, {String? semanticsLabel}) {
    final total = Padding(
      padding: const EdgeInsets.symmetric(horizontal: 8),
      child: Text(
        count,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        semanticsLabel: semanticsLabel,
        style: Theme.of(context).textTheme.labelMedium,
      ),
    );
    return Row(
      children: [
        Expanded(
          child: Text(title, maxLines: 1, overflow: TextOverflow.ellipsis),
        ),
        semanticsLabel == null ? Flexible(child: total) : total,
      ],
    );
  }

  Widget _refreshButton(Subscription source) {
    final updating = client.updatingSubscriptions.contains(source.id);
    return Builder(
      // Dismiss feedback for an old filter if the user switches sources.
      key: ValueKey(source.id),
      builder: (context) => IconButton(
        style: IconButton.styleFrom(minimumSize: const Size.square(48)),
        tooltip: updating ? 'Обновление…' : 'Обновить подписку',
        icon: Icon(updating ? Icons.hourglass_top : Icons.refresh),
        onPressed:
            updating ||
                client.profileSelectionLocked ||
                probes.running ||
                autoRequest != null ||
                choosing
            ? null
            : () => _refresh(context, source),
      ),
    );
  }

  Widget probeControls(List<Profile> profiles, {required bool filtered}) {
    final profileCount = filtered
        ? 'Профилей ${profiles.length} из ${client.profiles.length}'
        : 'Профилей ${profiles.length}';
    final detailStyle = Theme.of(context).textTheme.bodySmall;
    if (widget.quickPick && sort != 'tcp') {
      return Padding(
        padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
        child: Text(profileCount, style: detailStyle),
      );
    }
    final stats = probes.summary(profiles);
    final best = widget.quickPick ? null : probes.best(profiles);
    final bestTitle = best == null ? '' : mobileProfileTitle(best);
    final duplicateName =
        best != null &&
        profiles.any((p) => p != best && mobileProfileTitle(p) == bestTitle);
    final running = probes.running;
    final results = stats.answered + stats.failed;
    final compact =
        !widget.quickPick && client.running && !running && stats.total > 0;
    final counts = Text(
      '$profileCount  ·  TCP-адресов ${stats.total}',
      style: detailStyle,
    );
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 0, 12, 8),
      child: Column(
        children: [
          if (!widget.quickPick)
            Row(
              children: [
                Expanded(
                  child: compact
                      ? Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Wrap(
                              spacing: 8,
                              crossAxisAlignment: WrapCrossAlignment.center,
                              children: [
                                Text(
                                  'Пинг TCP',
                                  style: Theme.of(context).textTheme.labelLarge,
                                ),
                                Text(
                                  'Отключите VPN для замера',
                                  style: detailStyle,
                                ),
                              ],
                            ),
                            counts,
                          ],
                        )
                      : FilledButton.tonalIcon(
                          style: FilledButton.styleFrom(
                            minimumSize: const Size(48, 48),
                          ),
                          onPressed: running
                              ? probes.cancel
                              : !probes.allowed || stats.total == 0
                              ? null
                              : () => probes.start(profiles),
                          icon: Icon(running ? Icons.stop : Icons.speed),
                          label: running
                              ? probeProgress(
                                  () => Text(
                                    'Стоп · ${probes.completed}/${probes.total}',
                                  ),
                                )
                              : const Text('Пинг TCP'),
                        ),
                ),
                IconButton(
                  style: compact
                      ? IconButton.styleFrom(minimumSize: const Size.square(48))
                      : null,
                  tooltip: 'Как измеряется пинг TCP',
                  onPressed: () => showDialog<void>(
                    context: context,
                    builder: (context) => AlertDialog(
                      scrollable: true,
                      title: const Text('Пинг TCP'),
                      content: const Text(
                        'В текущем списке проверяется каждая пара адреса и порта. Общий результат получают только TCP-профили с одинаковыми адресом и портом, даже при разных SNI.\n\n'
                        'Velum замеряет время открытия TCP-соединения, включая поиск адреса через DNS. Лимит на адрес — 3 секунды. Учётные данные не отправляются. В быстром выборе видны последние замеры за этот сеанс.\n\n'
                        '«Выбрать по пингу TCP» предлагает сервер с наименьшей задержкой среди видимых профилей последней завершённой проверки. Выбор меняется только по нажатию.\n\n'
                        'Hysteria 2 и WireGuard используют UDP. Они не участвуют в проверке и выборе по пингу TCP.\n\n'
                        'Успешное соединение не гарантирует работу VPN. Для проверки одного TCP-сервера откройте его меню.',
                      ),
                      actions: [
                        TextButton(
                          onPressed: () => Navigator.pop(context),
                          child: const Text('Закрыть'),
                        ),
                      ],
                    ),
                  ),
                  icon: const Icon(Icons.info_outline),
                ),
              ],
            ),
          if (!compact)
            Align(
              alignment: AlignmentDirectional.centerStart,
              child: Padding(
                padding: const EdgeInsets.symmetric(vertical: 6),
                child: counts,
              ),
            ),
          if (!running && results > 0)
            Align(
              alignment: AlignmentDirectional.centerStart,
              child: Text(
                [
                  'Ответили ${stats.answered}',
                  if (stats.failed > 0) 'Без ответа ${stats.failed}',
                  if (stats.total > results)
                    'Без замера ${stats.total - results}',
                ].join('  ·  '),
                style: detailStyle,
              ),
            )
          else if (!running && stats.total == 0)
            const Text('Выбранные профили используют UDP. Пинг TCP недоступен.')
          else if (!running &&
              sort == 'tcp' &&
              (widget.quickPick || probes.allowed))
            Text(
              widget.quickPick
                  ? 'Замеров пока нет. При выключенном VPN нажмите «Пинг TCP» на вкладке «Серверы».'
                  : 'Нажмите «Пинг TCP», чтобы отсортировать серверы по задержке.',
            ),
          if (best != null)
            SizedBox(
              width: double.infinity,
              child: OutlinedButton(
                style: OutlinedButton.styleFrom(
                  minimumSize: const Size(48, 48),
                ),
                onPressed: choosing || best == client.profiles[client.selected]
                    ? null
                    : () {
                        if (probes.best(profiles) == best &&
                            client.profiles.contains(best)) {
                          choose(best);
                        }
                      },
                child: Column(
                  children: [
                    Text(
                      best == client.profiles[client.selected]
                          ? 'Уже выбран · лучший пинг TCP'
                          : 'Выбрать по пингу TCP',
                      textAlign: TextAlign.center,
                    ),
                    Text(
                      bestTitle,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                    if (duplicateName)
                      MobileProfileInfo(profile: best, showFullSni: true),
                  ],
                ),
              ),
            ),
          if (!widget.quickPick &&
              !running &&
              probes.allowed &&
              stats.failed > 0)
            Align(
              alignment: AlignmentDirectional.centerStart,
              child: TextButton.icon(
                style: TextButton.styleFrom(minimumSize: const Size(48, 48)),
                onPressed: () => probes.start(profiles.where(probes.failed)),
                icon: const Icon(Icons.refresh),
                label: const Text('Повторить для адресов без ответа'),
              ),
            ),
          if (running)
            probeProgress(
              () => LinearProgressIndicator(
                value: probes.completed / probes.total,
              ),
            )
          else if (!compact &&
              !widget.quickPick &&
              !probes.allowed &&
              stats.total > 0)
            Text(
              client.state == 'offline'
                  ? 'Для проверки TCP обновите статус VPN.'
                  : 'Отключите VPN Velum для замера TCP. Туннель влияет на результат.',
            ),
        ],
      ),
    );
  }

  List<Profile> autoTargets(Subscription source) => client
      .providerAutoCandidates(source)
      .where((p) => p.subscriptionId == source.id && p.proxyCheckSupported)
      .toList();

  bool canMeasure(Subscription source) =>
      probes.allowed &&
      !client.profileSelectionLocked &&
      !client.updatingSubscriptions.contains(source.id);

  void cancelAuto() {
    if (autoRequest == null) return;
    final request = autoRequest;
    setState(() {
      autoRequest = null;
      autoSource = null;
    });
    request?.cancel();
  }

  Future<void> chooseAuto(Subscription source, List<Profile> targets) async {
    final owner = client;
    final original = owner.profiles.elementAtOrNull(owner.selected);
    if (original == null ||
        asking ||
        choosing ||
        autoRequest != null ||
        probes.running) {
      return;
    }
    final session = owner.diagnosticSession;
    bool valid() =>
        mounted &&
        client == owner &&
        owner.diagnosticSession == session &&
        owner.profiles.elementAtOrNull(owner.selected) == original &&
        canMeasure(source) &&
        owner.subscriptions.contains(source) &&
        listEquals(targets, autoTargets(source));
    if (!valid()) return;

    asking = true;
    final mode = await chooseMobileCheck(
      context,
      providerCount: targets.length,
      tcp: probes.count(targets) > 0,
      https: true,
    );
    asking = false;
    if (mode == null || !valid()) return;
    final request = MobileAutoCheck(probes, targets, original, mode);
    // Invalidate queued writes as well as sockets. A cancelled worker can
    // finish after the next tap on this same subscription.
    void changed() {
      if (autoRequest == request && !valid()) cancelAuto();
    }

    setState(() {
      autoRequest = request;
      autoSource = source;
    });
    owner.addListener(changed);
    final ({Profile profile, String label})? choice;
    try {
      choice = await request.measure(() => setState(() {}));
    } finally {
      owner.removeListener(changed);
    }
    if (!mounted || autoRequest != request) return;
    if (!valid()) return cancelAuto();
    if (choice == null) {
      cancelAuto();
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            mode == MobileCheckMode.https
                ? request.failure
                : 'Ни один сервер не ответил по TCP',
          ),
        ),
      );
      return;
    }
    final best = choice.profile;
    var applied = best == original;
    if (!applied) {
      setState(() => choosing = true);
      await runMobileAction(context, () async {
        applied = await owner.selectAutomatic(
          original,
          best,
          allowed: () => autoRequest == request && valid(),
        );
      });
      if (!mounted) return;
      setState(() => choosing = false);
    }
    if (autoRequest != request) return;
    setState(() {
      autoRequest = null;
      autoSource = null;
    });
    if (applied &&
        owner.profiles.elementAtOrNull(owner.selected) == best &&
        probes.allowed) {
      if (mode == MobileCheckMode.https) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text(choice.label)));
      }
      finishSelection(best);
    }
  }

  Widget autoRow(Subscription source, List<Profile> targets) {
    final active = autoSource == source;
    final enabled = active
        ? !choosing
        : !choosing &&
              autoRequest == null &&
              !probes.running &&
              canMeasure(source);
    final title = safeSubscriptionTitle(source);
    final name = client.subscriptions.length == 1
        ? title
        : '№${client.subscriptions.indexOf(source) + 1} $title';
    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 0, 12, 8),
      child: MobileCard(
        child: ListTile(
          enabled: enabled,
          leading: Icon(
            active ? Icons.stop_circle_outlined : Icons.auto_awesome,
            color: enabled ? Theme.of(context).colorScheme.primary : null,
          ),
          title: Text(
            source.autoTitle.isEmpty ? 'Авто' : source.autoTitle,
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
          ),
          subtitle: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                'Профилей ${targets.length} · $name',
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
              ),
              if (active && choosing)
                const Text('Сохранение выбора…')
              else if (active && autoRequest?.progress != null)
                Text('Стоп · ${autoRequest!.progress}')
              else if (active) ...[
                probeProgress(
                  () => Text('Стоп · ${probes.completed}/${probes.total}'),
                ),
                probeProgress(
                  () => LinearProgressIndicator(
                    value: probes.total == 0
                        ? 0
                        : probes.completed / probes.total,
                  ),
                ),
              ] else
                Text(
                  client.running
                      ? 'Отключите VPN для автоподбора'
                      : 'Выбрать по HTTPS или TCP',
                ),
            ],
          ),
          onTap: active ? cancelAuto : () => chooseAuto(source, targets),
        ),
      ),
    );
  }

  Future<void> choose(Profile profile) async {
    final index = client.indexOf(profile);
    if (ModalRoute.of(context)?.isCurrent == false ||
        choosing ||
        index < 0 ||
        client.profiles[index].uri != profile.uri ||
        client.profileSelectionLocked) {
      return;
    }
    cancelAuto();
    final owner = client;
    final source = widget.initialSubscriptionId;
    if (index != client.selected || client.activeProfileMismatch) {
      setState(() => choosing = true);
      final ok = await runMobileAction(
        context,
        () => owner.activateProfile(index),
        command: client.running ? client : null,
      );
      if (!mounted) return;
      setState(() => choosing = false);
      if (!identical(owner, client) ||
          source != widget.initialSubscriptionId ||
          ModalRoute.of(context)?.isCurrent == false ||
          source != null && !owner.subscriptions.any((s) => s.id == source)) {
        return;
      }
      if (!ok) {
        // The current search may hide the server Android kept running.
        if (client.running &&
            client.activeProfile.isNotEmpty &&
            !client.activeProfileMismatch) {
          widget.onSelected();
        }
        return;
      }
      final current = owner.profiles.elementAtOrNull(owner.selected);
      if (current == null ||
          current.id != profile.id ||
          current.subscriptionId != profile.subscriptionId ||
          current.uri != profile.uri ||
          owner.activeProfileMismatch) {
        return;
      }
      finishSelection(current);
      return;
    }
    finishSelection(profile);
  }

  void finishSelection(Profile profile) {
    if (widget.initialSubscriptionId != null) {
      _sourceView[profile] = subscriptionId == widget.initialSubscriptionId
          ? (query: query, sort: sort)
          : null;
    }
    widget.onSelected();
  }

  void showQr(Profile profile) {
    if (!mounted) return;
    final dialog = MobileProfileQr(client: client, profile: profile);
    showDialog<void>(context: context, builder: (_) => dialog);
  }

  Future<_Removal?> _chooseRemoval(Profile profile) async {
    final title = 'Удалить сервер «${mobileProfileTitle(profile)}»?';
    final warning = client.autoConnectRemovalNotice(
      profile.subscriptionId,
      server: profile,
    );
    if (profile.subscriptionId == null || profile.wireGuard) {
      return await confirmRemoval(context, title + warning)
          ? _Removal.once
          : null;
    }
    return showDialog<_Removal>(
      context: context,
      builder: (context) {
        final route = ModalRoute.of(context)!;
        void close([_Removal? action]) {
          if (route.isCurrent) Navigator.pop(context, action);
        }

        return AlertDialog(
          insetPadding: const EdgeInsets.all(16),
          scrollable: true,
          title: Text(title),
          content: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            spacing: 8,
            children: [
              if (warning.isNotEmpty) Text(warning.trim()),
              const Text(
                'При следующем обновлении сервер вернётся, если он ещё есть у провайдера.',
              ),
              OutlinedButton(
                onPressed: () => close(_Removal.once),
                child: const Text('Удалить один раз'),
              ),
              const Text(
                'Если скрыть сервер, обновления его не добавят. Вернуть его можно в разделе «Подписки».',
              ),
              FilledButton.tonal(
                onPressed: () => close(_Removal.hide),
                child: const Text('Скрыть при обновлениях'),
              ),
              TextButton(onPressed: close, child: const Text('Отмена')),
            ],
          ),
        );
      },
    );
  }

  Future<void> openSource(String id) async {
    final owner = client;
    final selected = await openMobileSubscription(context, owner, id);
    if (!mounted || owner != client || selected == null) return;
    if (selected) {
      widget.onSelected();
    } else {
      widget.onImport();
    }
  }

  Future<void> edit(Profile profile, String action) async {
    if (action == 'source') {
      await openSource(profile.subscriptionId!);
      return;
    }
    if (action == 'personalCopy') {
      FocusScope.of(context).unfocus();
      await showMobileServerCopy(context, client, profile);
      return;
    }
    if (action == 'details') {
      FocusScope.of(context).unfocus();
      final pick = await showProfileInfo(
        context,
        profile,
        picker: widget.quickPick ? client : null,
      );
      if (mounted && pick == true) await choose(profile);
      return;
    }
    if (action == 'remove') {
      final source = client;
      final choice = await _chooseRemoval(profile);
      if (!mounted ||
          client != source ||
          choice == null ||
          client.profileSelectionLocked) {
        return;
      }
      final index = client.profiles.indexOf(profile);
      if (index < 0 || client.running && client.selected == index) return;
      await runMobileAction(
        context,
        () => choice == _Removal.hide
            ? client.hideSubscriptionProfile(profile)
            : client.remove(index),
      );
      return;
    }
    if (action == 'favorite') {
      await runMobileAction(
        context,
        () => client.toggleFavorite(client.indexOf(profile)),
      );
      return;
    }
    final title = mobileProfileTitle(profile);
    final name = await editMobileText(
      context,
      title: 'Имя сервера',
      // Do not hand a masked credential to the keyboard as editable text.
      value: title == profile.name ? title : '',
      hint: title == profile.name ? null : 'Введите новое название',
    );
    if (!mounted || name == null) return;
    final index = client.indexOf(profile);
    if (index < 0 || client.profiles[index].uri != profile.uri) return;
    await runMobileAction(context, () => client.rename(index, name));
  }

  // The client mutates its list in place. Keep only the current order,
  // without keeping removed profiles (and their credentials) alive.
  ({
    String? source,
    String sort,
    bool favorites,
    List<WeakReference<Profile>> input,
    List<WeakReference<Profile>> output,
  })?
  _order;

  bool _sameRows(List<WeakReference<Profile>> input) {
    final rows = client.profiles;
    if (rows.length != input.length) return false;
    for (var i = 0; i < rows.length; i++) {
      if (!identical(rows[i], input[i].target)) return false;
    }
    return true;
  }

  List<Profile> _orderedProfiles(String? source) {
    final order = _order;
    if (order != null &&
        order.source == source &&
        order.sort == sort &&
        order.favorites == favorites &&
        _sameRows(order.input)) {
      // All output rows still belong to client.profiles. Search, grouping
      // and live TCP results can freely mutate this per-build copy.
      return [for (final row in order.output) row.target!];
    }
    final rows = client.filteredProfiles(
      favoritesOnly: favorites,
      sort: sort == 'tcp' ? 'original' : sort,
      subscriptionId: source,
    );
    _order = (
      source: source,
      sort: sort,
      favorites: favorites,
      input: client.profiles
          .map(WeakReference<Profile>.new)
          .toList(growable: false),
      output: rows.map(WeakReference<Profile>.new).toList(growable: false),
    );
    return rows;
  }

  @override
  Widget build(BuildContext context) {
    if (widget.initialSubscriptionId != null &&
        subscriptionId == widget.initialSubscriptionId &&
        !client.subscriptions.any((s) => s.id == subscriptionId)) {
      _order = null;
      return _EmptyList(
        title: 'Подписка удалена',
        action: 'Назад',
        onImport: () => Navigator.pop(context),
      );
    }
    if (client.profiles.isEmpty) {
      _order = null;
      return _EmptyList(
        title: 'Нет серверов',
        action: 'Добавить сервер',
        onImport: widget.onImport,
        shortcuts: widget.emptyActions,
      );
    }
    final colors = Theme.of(context).colorScheme;
    final source = client.subscriptions
        .where((sub) => sub.id == subscriptionId)
        .firstOrNull;
    // A removed filter must never redirect a refresh to another provider.
    final refreshTarget = subscriptionId == null
        ? client.subscriptions.singleOrNull
        : source;
    final needle = query.trim().toLowerCase();
    // Leave room for the first match above the keyboard. Always show an
    // active source so the scope of the search remains visible.
    final hideSource =
        widget.quickPick &&
        source == null &&
        needle.isNotEmpty &&
        MediaQuery.viewInsetsOf(context).bottom > 0;
    final active = filter != _anyConnection;
    final filtered = needle.isNotEmpty || favorites || source != null || active;
    final numbers = duplicateProfileNumbers(client.profiles);
    final names = subscriptionLabels(client.subscriptions);
    final counts = _sourceStats(client).counts;
    final profiles = _orderedProfiles(source?.id);
    if (needle.isNotEmpty) {
      final terms = needle.split(RegExp(r'\s+'));
      profiles.removeWhere((profile) {
        final label = searchIndex[profile] ??= mobileSearchLabel(profile);
        return !terms.every(
          (term) =>
              label.contains(term) ||
              numbers.containsKey(profile) && term == '№${numbers[profile]}',
        );
      });
    }
    final candidates = active ? profiles.toList() : profiles;
    if (active) profiles.removeWhere((p) => !matches(p, filter));
    if (sort == 'tcp') probes.sort(profiles);
    final headings = <int, String>{};
    if (sort == 'source' && source == null) {
      final groups = <String?, List<Profile>>{};
      for (final profile in profiles) {
        (groups[profile.subscriptionId] ??= []).add(profile);
      }
      profiles.clear();
      for (final group in groups.entries) {
        final title = group.key == null
            ? 'Добавлены вручную'
            : names[group.key] ?? 'Подписка';
        headings[profiles.length] = '$title · ${group.value.length}';
        profiles.addAll(group.value);
      }
    }
    final current = client.activeProfileMismatch
        ? null
        : client.profiles.elementAtOrNull(client.selected);
    // Reserve space in the pinned search bar only for long lists. Use
    // the unfiltered count so typing never moves the other controls.
    final navigation =
        tabKey != null &&
        client.profiles.length * kMinInteractiveDimension >
            MediaQuery.sizeOf(context).height;
    return CustomScrollView(
      key: tabKey == null ? null : PageStorageKey((client, MobileServers)),
      controller: scroll,
      keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
      slivers: [
        PinnedHeaderSliver(
          child: ColoredBox(
            color: colors.surface,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(12, 6, 8, 8),
              child: Row(
                children: [
                  Expanded(
                    child: TextField(
                      key: const PageStorageKey('server-search'),
                      controller: search,
                      autocorrect: false,
                      enableSuggestions: false,
                      onChanged: changeSearch,
                      textInputAction: TextInputAction.search,
                      decoration: InputDecoration(
                        contentPadding:
                            navigation && MediaQuery.sizeOf(context).width < 360
                            ? const EdgeInsets.symmetric(
                                horizontal: 8,
                                vertical: 16,
                              )
                            : null,
                        hintText:
                            MediaQuery.sizeOf(context).width -
                                    (navigation ? 48 : 0) <
                                MediaQuery.textScalerOf(context).scale(16) * 21
                            ? 'Поиск'
                            : 'Поиск серверов',
                        hintMaxLines: 1,
                        suffixIcon: query.isEmpty
                            ? null
                            : IconButton(
                                tooltip: 'Очистить поиск',
                                icon: const Icon(Icons.close),
                                onPressed: () {
                                  search.clear();
                                  changeSearch('');
                                },
                              ),
                      ),
                    ),
                  ),
                  IconButton(
                    tooltip: 'Протокол и транспорт',
                    icon: Badge(
                      isLabelVisible: active,
                      child: Icon(Icons.tune, color: colors.primary),
                    ),
                    onPressed: candidates.isEmpty && !active
                        ? null
                        : () => filterConnections(candidates),
                  ),
                  PopupMenuButton<String>(
                    tooltip: 'Сортировка',
                    icon: ArenaGlyph(
                      'ArrowDownUp',
                      size: 20,
                      color: colors.primary,
                    ),
                    onSelected: (value) => changeView(() => sort = value),
                    itemBuilder: (_) => [
                      for (final option in sortOptions.entries)
                        CheckedPopupMenuItem(
                          value: option.key,
                          checked: option.key == sort,
                          child: Text(option.value),
                        ),
                    ],
                  ),
                  IconButton(
                    tooltip: favorites ? 'Все серверы' : 'Только избранные',
                    onPressed: () => changeView(() => favorites = !favorites),
                    icon: Icon(
                      favorites ? Icons.star : Icons.star_outline,
                      color: colors.primary,
                    ),
                  ),
                  if (navigation) listNavigation(current),
                ],
              ),
            ),
          ),
        ),
        if (active)
          SliverToBoxAdapter(
            child: Align(
              alignment: AlignmentDirectional.centerStart,
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 16),
                child: InputChip(
                  label: Text(
                    [?filter.protocol, ?filter.transport].join(' · '),
                  ),
                  onPressed: () => filterConnections(candidates),
                  onDeleted: () => changeView(() => filter = _anyConnection),
                  deleteButtonTooltipMessage: 'Сбросить протокол и транспорт',
                ),
              ),
            ),
          ),
        if (client.subscriptions.isNotEmpty && !hideSource)
          SliverToBoxAdapter(
            child: Padding(
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
              child: Row(
                children: [
                  Expanded(
                    child: Semantics(
                      label: 'Фильтр по подписке',
                      child: DropdownButton<String>(
                        isExpanded: true,
                        value: source?.id,
                        icon: const ArenaGlyph('ChevronDown', size: 20),
                        items: [
                          DropdownMenuItem(
                            child: widget.quickPick
                                ? const Text('Все источники')
                                : _sourceLabel(
                                    'Все источники',
                                    'Подписок ${client.subscriptions.length}',
                                  ),
                          ),
                          for (final sub in client.subscriptions)
                            DropdownMenuItem(
                              value: sub.id,
                              child: _sourceLabel(
                                names[sub.id]!,
                                '${counts[sub.id]!}',
                                semanticsLabel:
                                    'Всего серверов ${counts[sub.id]!}',
                              ),
                            ),
                        ],
                        onChanged: (id) =>
                            changeView(() => subscriptionId = id),
                      ),
                    ),
                  ),
                  if (!widget.quickPick &&
                      refreshTarget != null &&
                      hasSubscriptionLink(refreshTarget))
                    _refreshButton(refreshTarget),
                ],
              ),
            ),
          ),
        if (source != null && (favorites || needle.isNotEmpty || active))
          SliverToBoxAdapter(
            child: TextButton(
              style: TextButton.styleFrom(minimumSize: const Size.square(48)),
              onPressed: () => changeView(clearFilters),
              child: const Text('Все серверы этой подписки'),
            ),
          ),
        if (needle.isEmpty && !favorites && !active && client.androidVpn)
          for (final sub in source == null ? client.subscriptions : [source])
            if (autoTargets(sub) case final targets when targets.isNotEmpty)
              SliverToBoxAdapter(child: autoRow(sub, targets)),
        if (autoRequest == null &&
            (probes.running ||
                profiles.isNotEmpty &&
                    (!widget.quickPick || filtered || sort == 'tcp')))
          SliverToBoxAdapter(
            child: probeControls(profiles, filtered: filtered),
          ),
        if (client.connecting || client.state == 'offline')
          SliverToBoxAdapter(
            child: Padding(
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
              child: Text(
                client.connecting
                    ? 'Чтобы сменить сервер, остановите подключение на вкладке VPN.'
                    : 'Для смены сервера обновите статус на вкладке VPN.',
              ),
            ),
          ),
        if (profiles.isEmpty)
          SliverToBoxAdapter(
            child: Column(
              children: [
                if (favorites && needle.isEmpty && source == null && !active)
                  const Text('В избранном пока нет серверов')
                else
                  const Text('Ничего не найдено'),
                if (needle.isNotEmpty)
                  const Padding(
                    padding: EdgeInsets.fromLTRB(16, 4, 16, 8),
                    child: Text(
                      'Проверьте имя, адрес, SNI или транспорт.',
                      textAlign: TextAlign.center,
                    ),
                  ),
                TextButton(
                  style: TextButton.styleFrom(minimumSize: const Size(48, 48)),
                  onPressed: () => changeView(() {
                    clearFilters();
                    subscriptionId = null;
                  }),
                  child: const Text('Сбросить фильтры'),
                ),
              ],
            ),
          ),
        SliverList.builder(
          itemCount: profiles.length,
          itemBuilder: (context, index) {
            final profile = profiles[index];
            final selected = identical(current, profile);
            return Padding(
              key: ObjectKey(profile),
              padding: const EdgeInsets.fromLTRB(12, 0, 12, 8),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  if (headings[index] case final heading?)
                    Padding(
                      padding: const EdgeInsets.fromLTRB(4, 8, 4, 10),
                      child: Semantics(
                        header: true,
                        child: Text(
                          heading,
                          style: Theme.of(context).textTheme.titleSmall,
                        ),
                      ),
                    ),
                  MobileCard(
                    selected: selected,
                    child: ListTile(
                      contentPadding: const EdgeInsets.only(left: 14, right: 4),
                      leading: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          if (selected)
                            Icon(Icons.check_circle, color: colors.primary)
                          else if (!profile.favorite)
                            Icon(
                              Icons.radio_button_unchecked,
                              color: colors.onSurfaceVariant,
                            ),
                          if (profile.favorite)
                            Icon(
                              Icons.star,
                              color: colors.primary,
                              size: selected ? 18 : 24,
                              semanticLabel: 'В избранном',
                            ),
                        ],
                      ),
                      selected: selected,
                      selectedTileColor: colors.primary.withValues(alpha: .06),
                      enabled: !choosing && !client.profileSelectionLocked,
                      onTap: () => choose(profile),
                      title: Text(
                        mobileProfileTitle(profile),
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                      ),
                      subtitle: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          if (numbers[profile] case final number?)
                            Text(
                              '№$number',
                              semanticsLabel: 'Сервер №$number',
                              style: Theme.of(context).textTheme.labelMedium,
                            ),
                          MobileProfileInfo(
                            profile: profile,
                            showFullSni: numbers.containsKey(profile),
                          ),
                          probeProgress(() {
                            final label = probes.label(profile);
                            if (label == null) return const SizedBox.shrink();
                            return Text(
                              label,
                              style: TextStyle(
                                color: probes.failed(profile)
                                    ? colors.error
                                    : colors.primary,
                              ),
                            );
                          }),
                        ],
                      ),
                      trailing: widget.quickPick
                          ? IconButton(
                              tooltip: 'Параметры сервера',
                              style: IconButton.styleFrom(
                                minimumSize: const Size.square(48),
                              ),
                              icon: const Icon(Icons.info_outline),
                              onPressed: () => edit(profile, 'details'),
                            )
                          : PopupMenuButton<String>(
                              tooltip: 'Действия с сервером',
                              style: IconButton.styleFrom(
                                minimumSize: const Size.square(48),
                              ),
                              icon: const ArenaGlyph(
                                'MoreHorizontal',
                                size: 23,
                              ),
                              onSelected: (action) => edit(profile, action),
                              itemBuilder: (_) => [
                                const PopupMenuItem(
                                  value: 'details',
                                  child: Text('Параметры сервера'),
                                ),
                                if (names.containsKey(profile.subscriptionId))
                                  const PopupMenuItem(
                                    value: 'source',
                                    child: Text('Открыть подписку'),
                                  ),
                                if (VlessCopy.fromSubscription(profile) != null)
                                  const PopupMenuItem(
                                    value: 'personalCopy',
                                    child: Text('Создать личную копию'),
                                  ),
                                if (profile.tcpProbeSupported)
                                  PopupMenuItem(
                                    enabled:
                                        autoRequest == null &&
                                        probes.allowed &&
                                        !probes.running,
                                    onTap: () {
                                      if (mounted) probes.start([profile]);
                                    },
                                    child: const Text('Проверить TCP'),
                                  ),
                                PopupMenuItem(
                                  value: 'favorite',
                                  child: Text(
                                    profile.favorite
                                        ? 'Из избранного'
                                        : 'В избранное',
                                  ),
                                ),
                                const PopupMenuItem(
                                  value: 'rename',
                                  child: Text('Переименовать'),
                                ),
                                if (!profile.wireGuard)
                                  PopupMenuItem(
                                    // Keep the row even if a subscription refresh
                                    // rebuilds the list underneath the menu.
                                    onTap: () => showQr(profile),
                                    child: const Text('QR-код'),
                                  ),
                                PopupMenuItem(
                                  value: 'remove',
                                  enabled:
                                      !client.profileSelectionLocked &&
                                      !(selected && client.running),
                                  child: const Text('Удалить'),
                                ),
                              ],
                            ),
                    ),
                  ),
                ],
              ),
            );
          },
        ),
      ],
    );
  }
}

class MobileSubscriptions extends StatefulWidget {
  const MobileSubscriptions({
    super.key,
    required this.client,
    required this.onImport,
    this.emptyActions,
    this.onSelected,
    this.sourceId,
    this.fromSubscriptions = false,
  });
  final VelumClient client;
  final VoidCallback onImport;
  final VoidCallback? onSelected;
  final Widget? emptyActions;
  final String? sourceId;
  final bool fromSubscriptions;

  @override
  State<MobileSubscriptions> createState() => _MobileSubscriptionsState();
}

class _SubscriptionBatch {
  _SubscriptionBatch(this.total);
  final int total;
  int current = 1;
  bool stopping = false;
}

mixin _SubscriptionActions<T extends StatefulWidget> on State<T> {
  VelumClient get client;

  static final _summary = RegExp(
    r'^Импортировано (\d{1,3}) из (\d{1,3})\. Пропущено дублей (\d{1,3})\.(?: Скрыто (\d{1,3})\.)?$',
  );
  String? _importResult(Subscription sub) {
    final match = _summary.firstMatch(sub.importSummary);
    if (match == null) return null;
    if (sub.importFormat == null) return sub.importSummary;
    return 'Распознано записей в ответе провайдера · ${match[2]}\n'
        'Импортировано ${match[1]}. Пропущено дублей ${match[3]}.'
        '${match[4] == null ? '' : ' Скрыто ${match[4]}.'}';
  }

  bool _canReview(Subscription sub, int count) {
    // Older backups may contain profiles without a refresh timestamp.
    if (count == 0 && sub.lastUpdated == null && sub.error.isEmpty) {
      return false;
    }
    final uri = Uri.tryParse(sub.url);
    return uri != null &&
        uri.scheme == 'https' &&
        uri.host.isNotEmpty &&
        uri.userInfo.isEmpty;
  }

  String _failure(String error, int count) {
    final reason = _failureReason(error);
    return count > 0 ? '$reason Прежний список сохранён.' : reason;
  }

  String _failureReason(String error) {
    if (error == profileFileTooLargeMessage) return profileFileTooLargeMessage;
    final shorter = DeclinedReply.change(error);
    if (shorter != null) {
      return 'Серверов в новом ответе меньше (${shorter.after} вместо ${shorter.before}). Проверьте ответ подписки.';
    }
    final code = RegExp(r'^Подписка вернула HTTP (\d{3})\b').firstMatch(error);
    if (code != null) {
      return 'Обновление не удалось. Сервер вернул HTTP ${code[1]}.';
    }
    if (error == 'Импорт отменён. В JSON есть повторяющиеся поля.' ||
        error == 'Подписка содержит повреждённый JSON.' ||
        error == 'Сервер вернул пустой ответ подписки.' ||
        error == 'Сервер вернул неполный ответ подписки.' ||
        error == 'Истекло время ожидания ответа подписки.' ||
        error == 'Ожидается подписка в UTF-8.' ||
        error == 'Ожидается список ссылок или Base64-подписка.' ||
        error == 'Лимит — 500 профилей.' ||
        error == 'Подписка больше 1 МБ.' ||
        error == 'Подписка больше 8 МБ.' ||
        error == 'Слишком сложная структура JSON.' ||
        error ==
            'Провайдер не вернул JSON Xray. Проверьте поддержку полного списка.' ||
        error == 'Допустимо от 1 до 500 профилей.') {
      return error;
    }
    final json = safeXrayFailure(error);
    if (json != null) return json;
    final row = RegExp(
      r'^Импорт отменён\. Некорректная запись (\d{1,3} из \d{1,3})\.',
    ).firstMatch(error);
    if (row != null) {
      return 'Импорт отменён. Некорректная запись ${row[1]}. Проверьте формат подписки.';
    }
    return 'Не удалось обновить подписку. Проверьте подключение и формат ответа.';
  }

  Future<void> _copySummary(Subscription sub, int count) async {
    // Only numeric captures and fixed labels may leave the subscription card.
    final match = _summary.firstMatch(sub.importSummary);
    const defaults = Subscription(id: '', title: '', url: '');
    final summary = [
      'Velum · Профилей без фильтров · $count',
      if (sub.hiddenServers.isNotEmpty)
        'Скрыто сейчас · ${sub.hiddenServers.length}',
      if (sub.error.isNotEmpty)
        _failure(sub.error, count)
      else
        'Ошибка обновления не зарегистрирована.',
      if (sub.declinedReply case final reply?) reply.summary,
      if (match != null)
        'Последний успешный импорт · ${match[1]} из ${match[2]} распознанных записей. Дублей · ${match[3]}'
            '${match[4] == null ? '' : ' · Скрыто ${match[4]}'}'
      else
        'Нет данных о количестве записей в ответе.',
      'Формат последнего импорта · ${sub.importFormat?.label ?? 'неизвестен'}',
      'Нестандартный User-Agent сейчас · ${sub.userAgent == defaults.userAgent ? 'нет' : 'да'}',
    ].join('\n');
    String message;
    try {
      await Clipboard.setData(ClipboardData(text: summary));
      message = 'Сводка скопирована';
    } catch (_) {
      message = 'Не удалось скопировать сводку';
    }
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(message)));
  }

  Future<bool> _refresh(
    BuildContext context,
    Subscription sub, {
    bool silent = false,
  }) async {
    final source = client;
    if (source.updatingSubscriptions.contains(sub.id) ||
        !source.subscriptions.contains(sub)) {
      return false;
    }
    var failed = false;
    try {
      await client.updateSubscription(sub.id);
    } catch (_) {
      failed = true;
    }
    if (!context.mounted || client != source) return false;
    final latest = client.subscriptions
        .where((s) => s.id == sub.id)
        .firstOrNull;
    if (latest == null || latest.url != sub.url) return false;
    final confirmed =
        !failed &&
        latest.error.isEmpty &&
        latest.lastUpdated != null &&
        latest.lastUpdated != sub.lastUpdated;
    if (silent) return confirmed;
    final count = client.profiles
        .where((p) => p.subscriptionId == sub.id)
        .length;
    final String message;
    if (failed || latest.error.isNotEmpty) {
      message = _failure(latest.error, count);
    } else if (!confirmed) {
      message = 'Обновление не подтверждено.';
    } else {
      final result = _importResult(latest) ?? 'Серверы · $count';
      final format = latest.importFormat;
      message = format == null
          ? 'Подписка обновлена. $result'
          : 'Подписка обновлена. ${format.label}\n$result';
    }
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(
        SnackBar(
          content: Text(message),
          // A full subscription summary wraps across several lines on phones.
          duration: const Duration(seconds: 8),
          showCloseIcon: true,
        ),
      );
    return confirmed;
  }
}

class _MobileSubscriptionsState extends State<MobileSubscriptions>
    with _SubscriptionActions<MobileSubscriptions> {
  @override
  VelumClient get client => widget.client;
  final _search = TextEditingController();
  final _scroll = ScrollController();
  _SubscriptionBatch? _batch;
  // A replacement may reuse an ID. Only the exact checked revisions qualify.
  Set<Subscription>? _selection;

  bool _available(Subscription sub) =>
      !client.updatingSubscriptions.contains(sub.id) &&
      hasSubscriptionLink(sub);

  @override
  void initState() {
    super.initState();
    if (widget.sourceId == null && client.subscriptions.isNotEmpty) {
      final saved = PageStorage.maybeOf(context)
          ?.readState(context, identifier: (client, MobileSubscriptions));
      if (saved is String) _search.text = saved;
    }
  }

  @override
  void didUpdateWidget(MobileSubscriptions oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (client != oldWidget.client || client.subscriptions.isEmpty) {
      _search.clear();
    }
    if (client != oldWidget.client || widget.sourceId != oldWidget.sourceId) {
      _batch = null;
      _selection = null;
    } else if (client.subscriptions.length < 2) {
      _selection = null;
    } else {
      _selection?.retainAll(client.subscriptions.where(_available));
    }
  }

  @override
  void dispose() {
    _search.dispose();
    _scroll.dispose();
    super.dispose();
  }

  void _filter({bool clear = false}) {
    setState(() {
      if (clear) _search.clear();
      _stopPendingRequests();
    });
    PageStorage.maybeOf(context)?.writeState(
      context,
      _search.text,
      identifier: (client, MobileSubscriptions),
    );
    if (_scroll.hasClients && _scroll.offset != 0) _scroll.jumpTo(0);
  }

  // Changing scope must not start requests for now-hidden providers.
  // The current download still owns its response and finishes normally.
  void _stopPendingRequests() {
    final batch = _batch;
    if (batch != null && batch.current < batch.total) batch.stopping = true;
  }

  Future<void> _refreshBatch(List<Subscription> targets) async {
    if (_batch != null || targets.isEmpty) return;
    final batch = _SubscriptionBatch(targets.length);
    setState(() {
      _batch = batch;
      _selection = null;
    });
    if (_scroll.hasClients) _scroll.jumpTo(0);
    var updated = 0;
    // Keep the tap's scope. Skip rows edited or refreshed while waiting.
    for (final (index, sub) in targets.indexed) {
      if (!mounted || _batch != batch) return;
      if (batch.stopping) break;
      if (index > 0) setState(() => batch.current = index + 1);
      if (await _refresh(context, sub, silent: true)) updated++;
    }
    if (!mounted || _batch != batch) return;
    setState(() => _batch = null);
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(
        SnackBar(
          content: Text(
            batch.stopping
                ? 'Остановлено · обновлено $updated из ${batch.total}'
                : 'Обновлено подписок · $updated из ${batch.total}',
          ),
        ),
      );
  }

  Future<void> _options(BuildContext context, Subscription sub) async {
    final form = GlobalKey<FormState>();
    var name = safeSubscriptionTitle(sub);
    var minutes = '${sub.intervalMinutes}';
    var automatic = sub.autoUpdate;
    final initialAgent = sensitiveSubscriptionText(sub.userAgent)
        ? ''
        : sub.userAgent;
    var agent = initialAgent;
    var saving = false;
    String? error;

    await showDialog<void>(
      context: context,
      builder: (context) => StatefulBuilder(
        builder: (context, change) {
          Future<void> save() async {
            if (saving) return;
            final invalid = form.currentState!.validateGranularly();
            if (invalid.isNotEmpty) {
              final field = invalid.first;
              WidgetsBinding.instance.addPostFrameCallback((_) {
                if (field.mounted) Scrollable.ensureVisible(field.context);
              });
              return;
            }
            final current = client.subscriptions
                .where((s) => s.id == sub.id)
                .firstOrNull;
            if (client.updatingSubscriptions.contains(sub.id)) {
              change(() => error = 'Дождитесь завершения обновления.');
              return;
            }
            if (current == null ||
                current.url != sub.url ||
                current.title != sub.title ||
                current.userAgent != sub.userAgent ||
                current.autoUpdate != sub.autoUpdate ||
                current.intervalMinutes != sub.intervalMinutes) {
              change(
                () => error = 'Подписка изменилась. Откройте настройки заново.',
              );
              return;
            }
            final interval = int.parse(minutes.trim());
            if (name.trim() == safeSubscriptionTitle(sub) &&
                automatic == sub.autoUpdate &&
                interval == sub.intervalMinutes &&
                agent == initialAgent) {
              Navigator.pop(context);
              return;
            }
            change(() {
              error = null;
              saving = true;
            });
            try {
              await client.configureSubscription(
                sub.id,
                title: name.trim() == safeSubscriptionTitle(sub)
                    ? null
                    : name.trim(),
                intervalMinutes: interval == sub.intervalMinutes
                    ? null
                    : interval,
                autoUpdate: automatic == sub.autoUpdate ? null : automatic,
                userAgent: agent == initialAgent ? null : agent,
              );
              if (context.mounted) Navigator.pop(context);
            } catch (_) {
              if (!context.mounted) return;
              change(() {
                saving = false;
                error = 'Не удалось сохранить параметры подписки.';
              });
            }
          }

          return PopScope(
            canPop: !saving,
            child: Dialog.fullscreen(
              child: SingleChildScrollView(
                padding: const EdgeInsets.all(20),
                child: Form(
                  key: form,
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    spacing: 16,
                    children: [
                      Text(
                        'Настройки подписки',
                        style: Theme.of(context).textTheme.titleLarge,
                      ),
                      TextFormField(
                        enabled: !saving,
                        initialValue: name,
                        decoration: const InputDecoration(
                          labelText: 'Название',
                          errorMaxLines: 5,
                        ),
                        onChanged: (value) => name = value,
                        validator: (_) =>
                            name.trim().isEmpty ||
                                name.trim().length > 200 ||
                                sensitiveSubscriptionText(name)
                            ? 'Введите имя до 200 символов без ссылок и ключей.'
                            : null,
                      ),
                      SwitchListTile(
                        contentPadding: EdgeInsets.zero,
                        value: automatic,
                        title: const Text('Автообновление'),
                        subtitle: Text(
                          automatic
                              ? 'Пока Velum открыт'
                              : 'Сейчас подписка обновляется вручную',
                        ),
                        onChanged: saving
                            ? null
                            : (value) => change(() => automatic = value),
                      ),
                      MobileSubscriptionInterval(
                        initialMinutes: sub.intervalMinutes,
                        enabled: !saving,
                        onChanged: (value) => minutes = value,
                      ),
                      TextFormField(
                        enabled: !saving,
                        autocorrect: false,
                        enableSuggestions: false,
                        initialValue: agent,
                        decoration: const InputDecoration(
                          labelText: 'User-Agent',
                          errorMaxLines: 6,
                        ),
                        onChanged: (value) => agent = value,
                        validator: (_) => agent == initialAgent
                            ? null
                            : validateSubscriptionAgent(agent),
                      ),
                      if (initialAgent != sub.userAgent)
                        const Text(
                          'Значение скрыто. Оставьте поле пустым, чтобы сохранить его.',
                        ),
                      const Text(
                        'User-Agent отправляется провайдеру при загрузке подписки. Меняйте его только по инструкции провайдера. Не вводите пароли или токены.',
                      ),
                      if (error != null)
                        Text(
                          error!,
                          style: TextStyle(
                            color: Theme.of(context).colorScheme.error,
                          ),
                        ),
                      FilledButton(
                        style: FilledButton.styleFrom(
                          minimumSize: const Size.fromHeight(48),
                        ),
                        onPressed: saving ? null : save,
                        child: Text(saving ? 'Сохранение…' : 'Сохранить'),
                      ),
                      TextButton(
                        style: TextButton.styleFrom(
                          minimumSize: const Size.fromHeight(48),
                        ),
                        onPressed: saving ? null : () => Navigator.pop(context),
                        child: const Text('Отмена'),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          );
        },
      ),
    );
  }

  bool isActive(Subscription sub) => client.isActiveSubscription(sub.id);

  Future<void> remove(
    BuildContext context,
    Subscription sub,
    String label,
  ) async {
    final notice = client.autoConnectRemovalNotice(sub.id);
    final confirmed = await confirmRemoval(
      context,
      'Удалить подписку «$label» и все её серверы?$notice',
    );
    if (!context.mounted || !confirmed) return;
    if (!client.subscriptions.contains(sub) ||
        subscriptionLabels(client.subscriptions)[sub.id] != label ||
        client.autoConnectRemovalNotice(sub.id) != notice) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text(
            'Подписки изменились. Проверьте выбор перед удалением.',
          ),
        ),
      );
      return;
    }
    if (client.profileSelectionLocked || isActive(sub)) return;
    await runMobileAction(context, () => client.removeSubscription(sub.id));
  }

  @override
  Widget build(BuildContext context) {
    final id = widget.sourceId;
    if (id != null && !client.subscriptions.any((s) => s.id == id)) {
      return _EmptyList(
        title: 'Подписка удалена',
        action: widget.fromSubscriptions
            ? 'Назад к подпискам'
            : 'Назад к серверам',
        onImport: () => Navigator.pop(context),
      );
    }
    if (client.subscriptions.isEmpty) {
      return _EmptyList(
        title: 'Нет подписок',
        action: 'Добавить подписку',
        onImport: widget.onImport,
        shortcuts: widget.emptyActions,
      );
    }
    final colors = Theme.of(context).colorScheme;
    final all = client.subscriptions;
    final query = _search.text.trim().toLowerCase();
    final names = subscriptionLabels(all);
    final rows = all
        .where(
          (s) => id != null
              ? s.id == id
              : names[s.id]!.toLowerCase().contains(query),
        )
        .toList();
    final (:counts, :vless) = _sourceStats(client);
    final now = DateTime.now();
    return CustomScrollView(
      key: id == null ? PageStorageKey((client, MobileSubscriptions)) : null,
      controller: _scroll,
      keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
      slivers: [
        if (id == null &&
            (all.length > 1 || _search.text.isNotEmpty || _batch != null)) ...[
          PinnedHeaderSliver(
            child: ColoredBox(
              color: colors.surface,
              child: Padding(
                padding: const EdgeInsets.fromLTRB(12, 6, 12, 8),
                child: _selection == null
                    ? _searchBar(rows)
                    : _selectionBar(rows),
              ),
            ),
          ),
          SliverToBoxAdapter(
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16),
              child: _overview(rows, counts, now),
            ),
          ),
        ],
        SliverPadding(
          padding: const EdgeInsets.all(12),
          sliver: _cards(context, rows, counts, vless, names, now),
        ),
      ],
    );
  }

  Widget _searchBar(List<Subscription> rows) => Row(
    children: [
      Expanded(
        child: TextField(
          key: const PageStorageKey('subscription-search'),
          controller: _search,
          autocorrect: false,
          enableSuggestions: false,
          textInputAction: TextInputAction.search,
          onChanged: (_) => _filter(),
          decoration: InputDecoration(
            hintText:
                MediaQuery.sizeOf(context).width <
                    MediaQuery.textScalerOf(context).scale(16) * 21
                ? 'Поиск'
                : 'Поиск подписок',
            prefixIcon: const Icon(Icons.search),
            suffixIcon: _search.text.isEmpty
                ? null
                : IconButton(
                    tooltip: 'Очистить поиск',
                    icon: const Icon(Icons.close),
                    onPressed: () => _filter(clear: true),
                  ),
          ),
        ),
      ),
      if (_batch == null && rows.where(_available).length > 1)
        IconButton(
          tooltip: 'Выбрать подписки для обновления',
          onPressed: () {
            FocusScope.of(context).unfocus();
            setState(() => _selection = Set.identity());
          },
          icon: const Icon(Icons.checklist),
        ),
    ],
  );

  Widget _selectionBar(List<Subscription> rows) {
    final selection = _selection!;
    final compact =
        MediaQuery.sizeOf(context).width <
        MediaQuery.textScalerOf(context).scale(16) * 22;
    final targets = rows
        .where((s) => selection.contains(s) && _available(s))
        .toList();
    final label = 'Обновить выбранные (${targets.length})';
    return Row(
      children: [
        IconButton(
          tooltip: 'Отменить выбор',
          onPressed: () => setState(() => _selection = null),
          icon: const Icon(Icons.close),
        ),
        Expanded(
          child: FilledButton(
            style: FilledButton.styleFrom(
              minimumSize: const Size.square(48),
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 8),
            ),
            onPressed: targets.isEmpty
                ? null
                : () {
                    if (identical(_selection, selection)) {
                      _refreshBatch(targets);
                    }
                  },
            child: Text(
              compact ? 'Обновить (${targets.length})' : label,
              semanticsLabel: label,
            ),
          ),
        ),
      ],
    );
  }

  Widget _overview(
    List<Subscription> rows,
    Map<String, int> counts,
    DateTime now,
  ) {
    final total = client.subscriptions.length;
    final servers = rows.fold<int>(0, (n, sub) => n + counts[sub.id]!);
    final hiddenServers = counts.values.fold(0, (a, b) => a + b) - servers;
    final expired = rows.where((s) => s.expires?.isAfter(now) == false).length;
    final failed = rows.where((s) => s.error.isNotEmpty).toList();
    final hiddenErrors =
        client.subscriptions.where((s) => s.error.isNotEmpty).length -
        failed.length;
    final available = rows.where(_available).toList();
    final pending = available.where((s) => s.error.isNotEmpty).toList();
    final filtered = _search.text.trim().isNotEmpty;
    final refreshLabel = filtered
        ? 'Обновить найденные'
        : available.length == total
        ? 'Обновить все'
        : 'Обновить';
    final buttonStyle = TextButton.styleFrom(minimumSize: const Size(48, 48));
    final warning = TextStyle(color: Theme.of(context).colorScheme.error);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (rows.isEmpty)
          const Text('Ничего не найдено')
        else if (_selection == null)
          Wrap(
            spacing: 12,
            children: [
              Text(
                rows.length == total
                    ? 'Подписок $total'
                    : 'Подписок ${rows.length} из $total',
              ),
              Text('Серверов $servers'),
              if (expired > 0) Text('Истекло $expired', style: warning),
              if (failed.isNotEmpty)
                Text('Ошибок ${failed.length}', style: warning),
            ],
          ),
        if (rows.length < total)
          Text(
            'Скрыто поиском · серверов $hiddenServers'
            '${hiddenErrors > 0 ? ', ошибок $hiddenErrors' : ''}',
            style: Theme.of(context).textTheme.bodySmall
                ?.copyWith(color: hiddenErrors > 0 ? warning.color : null),
          ),
        if (_batch case final batch?) ...[
          Semantics(
            liveRegion: true,
            child: Text(
              batch.stopping
                  ? 'Завершаем текущую…'
                  : 'Обновление · ${batch.current} из ${batch.total}',
            ),
          ),
          if (!batch.stopping && batch.current < batch.total)
            TextButton.icon(
              style: buttonStyle,
              onPressed: () => setState(() => batch.stopping = true),
              icon: const Icon(Icons.stop_circle_outlined),
              label: const Text('Остановить после текущей'),
            ),
        ] else if (_selection == null)
          Wrap(
            spacing: 8,
            children: [
              if (pending.isNotEmpty)
                TextButton.icon(
                  style: buttonStyle,
                  onPressed: () => _refreshBatch(pending),
                  icon: const Icon(Icons.refresh),
                  label: Text('Повторить обновление (${pending.length})'),
                ),
              if (available.length > 1 && available.length != pending.length)
                TextButton.icon(
                  style: buttonStyle,
                  onPressed: () => _refreshBatch(available),
                  icon: const Icon(Icons.sync),
                  label: Text('$refreshLabel (${available.length})'),
                ),
            ],
          ),
      ],
    );
  }

  Future<void> _restore(BuildContext context, Subscription sub) async {
    final saved = await runMobileAction(
      context,
      () => client.resetHiddenServers(sub),
    );
    if (!saved || !context.mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(
        const SnackBar(
          content: Text(
            'При следующем обновлении вернутся все серверы, которые ещё есть у провайдера.',
          ),
        ),
      );
  }

  Future<void> _showSource(Subscription sub, _SourcePage page) async {
    // Navigator.push keeps this list mounted behind the detail page.
    if (_batch != null) setState(_stopPendingRequests);
    final source = client;
    final selected = await _openSourcePage(
      context,
      source,
      sub.id,
      page,
      fromSubscriptions: true,
    );
    if (!mounted || source != client || selected == null) return;
    if (selected) {
      widget.onSelected?.call();
    } else {
      widget.onImport();
    }
  }

  List<Widget> _status(Subscription sub, int count, DateTime now) {
    final colors = Theme.of(context).colorScheme;
    final expires = sub.expires?.toLocal();
    final expired = expires?.isAfter(now) == false;
    final used = sub.usedBytes;
    final limit = sub.total;
    return [
      if (sub.error.isNotEmpty)
        Text(_failure(sub.error, count), style: TextStyle(color: colors.error)),
      if (sub.declinedReply case final reply?) Text(reply.summary),
      if (sub.lastUpdated case final updated?)
        Text(
          sub.error.isEmpty
              ? 'Обновлено ${arenaDate(updated.toLocal())}'
              : 'Последнее успешное обновление · ${arenaDate(updated.toLocal())}',
        ),
      if (used != null && limit != null && limit > 0) ...[
        const SizedBox(height: 12),
        Text(
          used >= limit
              ? 'Лимит исчерпан'
              : 'Осталось ${arenaBytes(limit - used)}',
          style: TextStyle(
            color: used >= limit ? colors.error : colors.primary,
          ),
        ),
        Text('${arenaBytes(used)} / ${arenaBytes(limit)}'),
        const SizedBox(height: 6),
        LinearProgressIndicator(
          value: (used / limit).clamp(0, 1),
          semanticsLabel: 'Использовано по подписке',
          borderRadius: BorderRadius.circular(4),
          minHeight: 6,
        ),
        const SizedBox(height: 8),
      ] else ...[
        if (used != null)
          Text('Использовано · ${arenaBytes(used)}')
        else if ((sub.upload ?? -1) >= 0)
          Text('Отправлено · ${arenaBytes(sub.upload)}')
        else if ((sub.download ?? -1) >= 0)
          Text('Получено · ${arenaBytes(sub.download)}'),
        if (limit != null && limit > 0) Text('Лимит · ${arenaBytes(limit)}'),
      ],
      if (expires != null)
        Text(
          expired
              ? 'Срок истёк · ${arenaDate(expires)}'
              : expires.difference(now).inDays == 0
              ? 'Менее суток · до ${arenaDate(expires)}'
              : 'До ${arenaDate(expires)}',
          style: expired ? TextStyle(color: colors.error) : null,
        ),
    ];
  }

  Widget _compactCard(
    Subscription sub,
    String name,
    Widget header,
    Widget refresh,
    List<Widget> status,
  ) {
    final colors = Theme.of(context).colorScheme;
    final updating = client.updatingSubscriptions.contains(sub.id);
    final selection = _selection;
    final checked = selection?.contains(sub) ?? false;
    final available = _available(sub);
    final active = isActive(sub);
    final selected =
        client.profiles.elementAtOrNull(client.selected)?.subscriptionId ==
        sub.id;

    return MobileCard(
      key: ValueKey(sub.id),
      selected: selection == null ? active || selected : checked,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(14, 6, 14, 12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            header,
            if (selection != null)
              CheckboxListTile(
                value: checked,
                contentPadding: EdgeInsets.zero,
                title: Text(
                  available
                      ? 'Выбрать'
                      : updating
                      ? 'Обновление…'
                      : 'Обновление недоступно',
                  semanticsLabel: available
                      ? 'Выбрать для обновления · $name'
                      : null,
                ),
                onChanged: !available
                    ? null
                    : (value) => setState(() {
                        if (value == true) {
                          selection.add(sub);
                        } else {
                          selection.remove(sub);
                        }
                      }),
              )
            else
              OverflowBar(
                alignment: MainAxisAlignment.spaceBetween,
                spacing: 8,
                overflowSpacing: 4,
                children: [
                  refresh,
                  TextButton.icon(
                    style: TextButton.styleFrom(
                      minimumSize: const Size.square(48),
                      padding: const EdgeInsets.symmetric(horizontal: 6),
                    ),
                    onPressed: () => _showSource(sub, _SourcePage.subscription),
                    label: Text(
                      'Управление',
                      semanticsLabel: 'Управление · $name',
                    ),
                    icon: const Icon(Icons.tune),
                  ),
                ],
              ),
            const SizedBox(height: 6),
            DefaultTextStyle(
              style: Theme.of(context).textTheme.bodySmall!
                  .copyWith(color: colors.onSurfaceVariant),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Wrap(
                    spacing: 10,
                    children: [
                      if (active || selected)
                        Text(
                          active ? 'В сеансе VPN' : 'Выбран сервер',
                          style: TextStyle(color: colors.primary),
                        ),
                      Text(
                        sub.autoUpdate
                            ? 'Авто · ${subscriptionIntervalLabel(sub.intervalMinutes)}'
                            : 'Обновление вручную',
                      ),
                      if (sub.hiddenServers.isNotEmpty)
                        Text('Скрыто серверов · ${sub.hiddenServers.length}'),
                    ],
                  ),
                  ...status,
                ],
              ),
            ),
            if (selection == null &&
                sub.error.isNotEmpty &&
                hasSubscriptionLink(sub))
              TextButton.icon(
                style: TextButton.styleFrom(minimumSize: const Size.square(48)),
                icon: const Icon(Icons.fact_check_outlined),
                label: const Text('Проверить ответ подписки'),
                onPressed: updating
                    ? null
                    : () => reviewSubscription(context, client, sub),
              ),
          ],
        ),
      ),
    );
  }

  Widget _cards(
    BuildContext context,
    List<Subscription> rows,
    Map<String, int> counts,
    Set<String> vless,
    Map<String, String> names,
    DateTime now,
  ) {
    final colors = Theme.of(context).colorScheme;
    return SliverList.separated(
      itemCount: rows.length,
      separatorBuilder: (_, _) => const SizedBox(height: 12),
      itemBuilder: (_, index) {
        final sub = rows[index];
        final count = counts[sub.id]!;
        final updating = client.updatingSubscriptions.contains(sub.id);
        final header = OverflowBar(
          alignment: MainAxisAlignment.spaceBetween,
          spacing: 12,
          children: [
            Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                ArenaGlyph('Layers', size: 22, color: colors.primary),
                const SizedBox(width: 12),
                Flexible(
                  child: Text(
                    names[sub.id]!,
                    style: Theme.of(context).textTheme.titleMedium
                        ?.copyWith(fontWeight: FontWeight.bold),
                  ),
                ),
              ],
            ),
            TextButton.icon(
              style: TextButton.styleFrom(
                alignment: Alignment.centerLeft,
                minimumSize: const Size.square(48),
                padding: EdgeInsets.zero,
              ),
              onPressed: count == 0
                  ? null
                  : () => _showSource(sub, _SourcePage.servers),
              label: Text('Серверы · $count'),
              iconAlignment: IconAlignment.end,
              icon: count == 0
                  ? null
                  : const Icon(Icons.chevron_right, size: 20),
            ),
          ],
        );
        final refresh = FilledButton.tonalIcon(
          style: FilledButton.styleFrom(minimumSize: const Size(48, 48)),
          onPressed: updating ? null : () => _refresh(context, sub),
          icon: const Icon(Icons.refresh),
          label: Text(updating ? 'Обновление…' : 'Обновить'),
        );
        final status = _status(sub, count, now);
        if (widget.sourceId == null && client.subscriptions.length > 1) {
          return _compactCard(sub, names[sub.id]!, header, refresh, status);
        }
        final canReview = _canReview(sub, count);
        // The import notice is transient. Only this exact source revision can
        // explain why optional Xray discovery kept the compact response.
        final compactNotice =
            canReview &&
                !updating &&
                !sub.fullXray &&
                !sub.originalOnly &&
                sub.error.isEmpty
            ? client.discoveryMessage(sub)
            : null;
        final offerXray = offerMobileXrayReview(
          sub,
          hasVless: vless.contains(sub.id),
          notice: compactNotice,
        );
        final reviewLabel = offerXray
            ? 'Сравнить с полным списком Xray'
            : 'Проверить ответ подписки';
        return MobileCard(
          key: ValueKey(sub.id),
          child: Padding(
            padding: const EdgeInsets.all(16),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                header,
                const SizedBox(height: 8),
                refresh,
                _ProviderMessage(key: ObjectKey(sub), source: sub),
                if (sub.hiddenServers.isNotEmpty) ...[
                  Text('Скрыто серверов · ${sub.hiddenServers.length}'),
                  TextButton.icon(
                    style: TextButton.styleFrom(
                      minimumSize: const Size.square(48),
                    ),
                    onPressed: updating ? null : () => _restore(context, sub),
                    icon: const Icon(Icons.visibility_outlined),
                    label: const Text('Вернуть все при следующем обновлении'),
                  ),
                ],
                Tooltip(
                  message: 'Настройки подписки',
                  child: ListTile(
                    contentPadding: EdgeInsets.zero,
                    enabled: !updating,
                    leading: const Icon(Icons.edit_outlined),
                    title: const Text('Название и интервал обновления'),
                    subtitle: const Text('Изменить'),
                    trailing: const Icon(Icons.chevron_right),
                    onTap: updating ? null : () => _options(context, sub),
                  ),
                ),
                if (hasSubscriptionLink(sub))
                  ListTile(
                    contentPadding: EdgeInsets.zero,
                    leading: const Icon(Icons.link),
                    title: const Text('Ссылка подписки'),
                    subtitle: const Text('Показать или изменить адрес'),
                    trailing: const Icon(Icons.chevron_right),
                    onTap: () => showSubscriptionLink(context, client, sub),
                  ),
                SubscriptionRoutingTile(
                  client: client,
                  source: sub,
                  showNextStep: true,
                ),
                if (canReview) ...[
                  const SizedBox(height: 8),
                  if (compactNotice ?? originalOnlyHint(sub, client.profiles)
                      case final notice?) ...[
                    Text(notice),
                    const SizedBox(height: 8),
                  ],
                  OutlinedButton(
                    style: OutlinedButton.styleFrom(
                      minimumSize: const Size.square(48),
                    ),
                    onPressed: updating
                        ? null
                        : () => reviewSubscription(
                            context,
                            client,
                            sub,
                            preferFullXray: offerXray,
                          ),
                    child: Text(reviewLabel, textAlign: TextAlign.center),
                  ),
                ],
                const SizedBox(height: 8),
                Tooltip(
                  message: 'Удалить подписку',
                  // The button already has this label. Android otherwise
                  // exposes a second, non-actionable accessibility node.
                  excludeFromSemantics: true,
                  child: TextButton.icon(
                    style: TextButton.styleFrom(
                      minimumSize: const Size.square(48),
                      foregroundColor: colors.error,
                    ),
                    icon: const ArenaGlyph('Trash2', size: 20),
                    label: const Text('Удалить подписку'),
                    onPressed:
                        updating ||
                            client.profileSelectionLocked ||
                            isActive(sub)
                        ? null
                        : () => remove(context, sub, names[sub.id]!),
                  ),
                ),
                if (isActive(sub))
                  const Text('Чтобы удалить эту подписку, отключите VPN.'),
                const SizedBox(height: 12),
                ...status,
                if (sub.fullXray) const Text('Источник · полный список Xray'),
                if (_importResult(sub) case final result?) ...[
                  const SizedBox(height: 8),
                  if (sub.error.isNotEmpty ||
                      sub.hiddenServers.isNotEmpty ||
                      sub.importSummary.contains('Скрыто'))
                    const Text('Последний успешный импорт'),
                  if (sub.importFormat case final format?)
                    Text('Формат ответа · ${format.label}'),
                  Text(result),
                ],
                TextButton.icon(
                  style: TextButton.styleFrom(minimumSize: const Size(48, 48)),
                  onPressed: updating ? null : () => _copySummary(sub, count),
                  icon: const Icon(Icons.copy),
                  label: const Text('Скопировать сводку без личных данных'),
                ),
                const Divider(height: 24),
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  title: const Text('Автообновление'),
                  subtitle: Text(
                    'Интервал · ${subscriptionIntervalLabel(sub.intervalMinutes)}',
                  ),
                  value: sub.autoUpdate,
                  onChanged: updating
                      ? null
                      : (value) => runMobileAction(
                          context,
                          () => client.configureSubscription(
                            sub.id,
                            autoUpdate: value,
                          ),
                        ),
                ),
                ExpansionTile(
                  key: PageStorageKey(sub.id),
                  tilePadding: EdgeInsets.zero,
                  expandedCrossAxisAlignment: CrossAxisAlignment.start,
                  childrenPadding: const EdgeInsets.only(bottom: 12),
                  title: const Text('Как считается число серверов'),
                  children: [
                    const Text(
                      'Здесь учтены все профили подписки. Если в «Серверах» их меньше, сбросьте поиск и фильтры. '
                      'Пинг TCP считает уникальные пары адреса и порта без UDP-профилей.',
                    ),
                    const SizedBox(height: 8),
                    Text(
                      canReview
                          ? 'Список зависит от формата подписки и User-Agent. '
                                'Нажмите «$reviewLabel», чтобы сравнить количество серверов до сохранения.'
                          : 'Список на этом устройстве может зависеть от формата подписки и User-Agent. '
                                'Уточните значение у провайдера. После смены User-Agent в настройках подписки нажмите «Обновить».',
                    ),
                  ],
                ),
              ],
            ),
          ),
        );
      },
    );
  }
}

class _EmptyList extends StatelessWidget {
  const _EmptyList({
    required this.title,
    required this.action,
    required this.onImport,
    this.shortcuts,
  });
  final String title;
  final String action;
  final VoidCallback onImport;
  final Widget? shortcuts;

  @override
  Widget build(BuildContext context) => Center(
    child: SingleChildScrollView(
      padding: const EdgeInsets.all(20),
      child: Column(
        children: [
          if (shortcuts != null) ...[
            Icon(
              Icons.folder_open_rounded,
              size: 60,
              color: Theme.of(context).colorScheme.onSurfaceVariant,
            ),
            const SizedBox(height: 12),
          ],
          Text(title, style: Theme.of(context).textTheme.titleLarge),
          if (shortcuts != null) ...[
            const SizedBox(height: 8),
            Text(
              'Вставьте ссылку, откройте файл или отсканируйте QR-код.',
              textAlign: TextAlign.center,
              style: TextStyle(
                color: Theme.of(context).colorScheme.onSurfaceVariant,
              ),
            ),
          ],
          const SizedBox(height: 16),
          shortcuts ?? FilledButton(onPressed: onImport, child: Text(action)),
        ],
      ),
    ),
  );
}

// Disclosure belongs to one immutable subscription revision. ObjectKey keeps
// the address and the message out of key diagnostics.
class _ProviderMessage extends StatefulWidget {
  const _ProviderMessage({required super.key, required this.source});

  final Subscription source;

  @override
  State<_ProviderMessage> createState() => _ProviderMessageState();
}

class _ProviderMessageState extends State<_ProviderMessage> {
  bool expanded = false;

  @override
  Widget build(BuildContext context) {
    final message = providerAnnouncement(widget.source.announceText);
    if (message.isEmpty) return const SizedBox.shrink();

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Semantics(
          expanded: expanded,
          child: TextButton(
            style: TextButton.styleFrom(
              minimumSize: const Size.square(48),
              padding: EdgeInsets.zero,
            ),
            onPressed: () => setState(() => expanded = !expanded),
            child: Row(
              children: [
                const Expanded(child: Text('Сообщение провайдера')),
                Icon(expanded ? Icons.expand_less : Icons.expand_more),
              ],
            ),
          ),
        ),
        if (expanded) SelectionContainer.disabled(child: Text(message)),
      ],
    );
  }
}
