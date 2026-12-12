import 'package:flutter/material.dart';

import 'arena_icons.dart';
import 'arena_orb.dart';
import 'client.dart';
import 'mobile_actions.dart';
import 'mobile_probes.dart';
import 'mobile_profile_qr.dart';
import 'mobile_profile_info.dart';

class MobileServers extends StatefulWidget {
  const MobileServers({
    super.key,
    required this.client,
    required this.onSelected,
    required this.onImport,
    this.connect,
  });
  final VelumClient client;
  final VoidCallback onSelected;
  final VoidCallback onImport;
  final MobileTcpConnect? connect;

  @override
  State<MobileServers> createState() => _MobileServersState();
}

class _MobileServersState extends State<MobileServers> {
  VelumClient get client => widget.client;
  late MobileProbes probes;
  late final AppLifecycleListener lifecycle;
  String query = '';
  bool favorites = false;
  String sort = 'name';
  String? subscriptionId;

  static const sortOptions = {
    'name': 'По имени',
    'original': 'Исходный порядок',
    'protocol': 'По протоколу',
    'tcp': 'По задержке TCP',
  };

  @override
  void initState() {
    super.initState();
    probes = MobileProbes(client, connect: widget.connect)..addListener(update);
    lifecycle = AppLifecycleListener(onInactive: () => probes.cancel());
  }

  @override
  void didUpdateWidget(MobileServers oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (client != oldWidget.client) {
      probes
        ..removeListener(update)
        ..dispose();
      probes = MobileProbes(client, connect: widget.connect)
        ..addListener(update);
    }
  }

  void update() => setState(() {});

  @override
  void dispose() {
    lifecycle.dispose();
    probes
      ..removeListener(update)
      ..dispose();
    super.dispose();
  }

  Widget probeControls(List<Profile> profiles) {
    final count = probes.count(profiles);
    final running = probes.running;
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 0, 12, 8),
      child: Column(
        children: [
          Row(
            children: [
              Expanded(
                child: FilledButton.tonalIcon(
                  style: FilledButton.styleFrom(
                    minimumSize: const Size(48, 48),
                  ),
                  onPressed: running
                      ? probes.cancel
                      : !probes.allowed || count == 0
                      ? null
                      : () => probes.start(profiles),
                  icon: Icon(running ? Icons.stop : Icons.speed),
                  label: Text(
                    running
                        ? 'Стоп · ${probes.completed}/${probes.total}'
                        : 'Пинг TCP · $count',
                  ),
                ),
              ),
              IconButton(
                tooltip: 'Как измеряется пинг TCP',
                onPressed: () => showDialog<void>(
                  context: context,
                  builder: (context) => AlertDialog(
                    scrollable: true,
                    title: const Text('Пинг TCP'),
                    content: const Text(
                      'Число на кнопке показывает количество разных адресов и портов в отфильтрованном списке.\n\n'
                      'Velum замеряет время открытия TCP-соединения, включая поиск адреса через DNS. Лимит на адрес — 3 секунды. Учётные данные не отправляются.\n\n'
                      'Успешное соединение не гарантирует работу VPN. Hysteria 2 использует UDP и пропускается. Для проверки одного сервера откройте его меню.',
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
          if (running)
            LinearProgressIndicator(value: probes.completed / probes.total)
          else if (!probes.allowed)
            Text(
              client.state == 'offline'
                  ? 'Для проверки TCP обновите статус VPN.'
                  : 'Отключите VPN Velum для замера TCP. Туннель влияет на результат.',
            ),
        ],
      ),
    );
  }

  Future<void> choose(Profile profile) async {
    final index = client.indexOf(profile);
    if (index < 0 || client.profileSelectionLocked) return;
    if (index != client.selected || client.activeProfileMismatch) {
      final ok = await runMobileAction(
        context,
        () => client.activateProfile(index),
        command: client.running ? client : null,
      );
      if (!mounted) return;
      if (!ok) {
        // The current search may hide the server Android kept running.
        if (client.running &&
            client.activeProfile.isNotEmpty &&
            !client.activeProfileMismatch) {
          widget.onSelected();
        }
        return;
      }
      if (client.indexOf(profile) != client.selected) return;
    }
    widget.onSelected();
  }

  void showQr(Profile profile) {
    if (!mounted) return;
    final dialog = MobileProfileQr(client: client, profile: profile);
    showDialog<void>(context: context, builder: (_) => dialog);
  }

  Future<void> edit(Profile profile, String action) async {
    if (action == 'details') {
      await showProfileInfo(context, profile);
      return;
    }
    if (action == 'remove') {
      final confirmed = await confirmRemoval(
        context,
        'Удалить сервер «${profile.name}»?',
      );
      if (!mounted || !confirmed || client.profileSelectionLocked) return;
      final index = client.indexOf(profile);
      if (index < 0 || client.running && client.selected == index) return;
      await runMobileAction(context, () => client.remove(index));
      return;
    }
    if (action == 'favorite') {
      await runMobileAction(
        context,
        () => client.toggleFavorite(client.indexOf(profile)),
      );
      return;
    }
    final name = await editMobileText(
      context,
      title: 'Имя сервера',
      value: profile.name,
    );
    if (!mounted || name == null) return;
    await runMobileAction(
      context,
      () => client.rename(client.indexOf(profile), name),
    );
  }

  @override
  Widget build(BuildContext context) {
    if (client.profiles.isEmpty) {
      return _EmptyList(
        title: 'Нет серверов',
        action: 'Добавить сервер',
        onImport: widget.onImport,
      );
    }
    final colors = Theme.of(context).colorScheme;
    final source = client.subscriptions
        .where((sub) => sub.id == subscriptionId)
        .firstOrNull;
    final profiles = client.filteredProfiles(
      query: query,
      favoritesOnly: favorites,
      sort: sort == 'tcp' ? 'original' : sort,
      subscriptionId: source?.id,
    );
    if (sort == 'tcp') probes.sort(profiles);
    return CustomScrollView(
      keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
      slivers: [
        SliverPadding(
          padding: const EdgeInsets.fromLTRB(12, 4, 12, 12),
          sliver: SliverToBoxAdapter(
            child: Row(
              children: [
                Expanded(
                  child: TextField(
                    onChanged: (text) => setState(() => query = text),
                    decoration: const InputDecoration(
                      hintText: 'Поиск серверов',
                      prefixIcon: Icon(Icons.search),
                    ),
                  ),
                ),
                PopupMenuButton<String>(
                  tooltip: 'Сортировка',
                  icon: ArenaGlyph(
                    'ArrowDownUp',
                    size: 20,
                    color: colors.primary,
                  ),
                  onSelected: (value) => setState(() => sort = value),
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
                  onPressed: () => setState(() => favorites = !favorites),
                  icon: Icon(
                    favorites ? Icons.star : Icons.star_outline,
                    color: colors.primary,
                  ),
                ),
              ],
            ),
          ),
        ),
        if (client.subscriptions.isNotEmpty)
          SliverToBoxAdapter(
            child: Padding(
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
              child: Semantics(
                label: 'Фильтр по подписке',
                child: DropdownButton<String>(
                  isExpanded: true,
                  value: source?.id,
                  icon: const ArenaGlyph('ChevronDown', size: 20),
                  items: [
                    const DropdownMenuItem(child: Text('Все источники')),
                    for (final sub in client.subscriptions)
                      DropdownMenuItem(
                        value: sub.id,
                        child: Text(
                          sub.title,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                  ],
                  onChanged: (id) => setState(() => subscriptionId = id),
                ),
              ),
            ),
          ),
        if (profiles.isNotEmpty || probes.running)
          SliverToBoxAdapter(child: probeControls(profiles)),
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
          const SliverToBoxAdapter(
            child: Center(child: Text('Ничего не найдено')),
          ),
        SliverList.builder(
          itemCount: profiles.length,
          itemBuilder: (context, index) {
            final profile = profiles[index];
            final selected =
                client.profiles[client.selected].id == profile.id &&
                !client.activeProfileMismatch;
            return Padding(
              key: ValueKey(profile.id),
              padding: const EdgeInsets.fromLTRB(12, 0, 12, 8),
              child: MobileCard(
                child: ListTile(
                  contentPadding: const EdgeInsets.only(left: 14, right: 4),
                  leading: Icon(
                    selected
                        ? Icons.check_circle
                        : Icons.radio_button_unchecked,
                    color: selected ? colors.primary : colors.onSurfaceVariant,
                  ),
                  selected: selected,
                  selectedTileColor: colors.primary.withValues(alpha: .06),
                  enabled: !client.profileSelectionLocked,
                  onTap: () => choose(profile),
                  title: Text(
                    '${profile.favorite ? "★ " : ""}${profile.name}',
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                  ),
                  subtitle: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      MobileProfileInfo(profile: profile),
                      if (probes.label(profile) case final label?)
                        Text(label, style: TextStyle(color: colors.primary)),
                    ],
                  ),
                  trailing: PopupMenuButton<String>(
                    tooltip: 'Действия с сервером',
                    style: IconButton.styleFrom(
                      minimumSize: const Size.square(48),
                    ),
                    icon: const ArenaGlyph('MoreHorizontal', size: 23),
                    onSelected: (action) => edit(profile, action),
                    itemBuilder: (_) => [
                      const PopupMenuItem(
                        value: 'details',
                        child: Text('Параметры сервера'),
                      ),
                      if (profile.tcpProbeSupported)
                        PopupMenuItem(
                          enabled: probes.allowed && !probes.running,
                          onTap: () {
                            if (mounted) probes.start([profile]);
                          },
                          child: const Text('Проверить TCP'),
                        ),
                      PopupMenuItem(
                        value: 'favorite',
                        child: Text(
                          profile.favorite ? 'Из избранного' : 'В избранное',
                        ),
                      ),
                      const PopupMenuItem(
                        value: 'rename',
                        child: Text('Переименовать'),
                      ),
                      PopupMenuItem(
                        // Capture the row that opened the menu, even if a
                        // subscription refresh rebuilds the list underneath.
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
            );
          },
        ),
      ],
    );
  }
}

class MobileSubscriptions extends StatelessWidget {
  const MobileSubscriptions({
    super.key,
    required this.client,
    required this.onImport,
  });
  final VelumClient client;
  final VoidCallback onImport;

  bool isActive(Subscription sub) =>
      client.running &&
      client.profiles.isNotEmpty &&
      client.profiles[client.selected].subscriptionId == sub.id;

  Future<void> remove(BuildContext context, Subscription sub) async {
    final confirmed = await confirmRemoval(
      context,
      'Удалить подписку «${sub.title}» и все её серверы?',
    );
    if (!context.mounted ||
        !confirmed ||
        client.profileSelectionLocked ||
        isActive(sub)) {
      return;
    }
    await runMobileAction(context, () => client.removeSubscription(sub.id));
  }

  @override
  Widget build(BuildContext context) {
    if (client.subscriptions.isEmpty) {
      return _EmptyList(
        title: 'Нет подписок',
        action: 'Добавить подписку',
        onImport: onImport,
      );
    }
    final colors = Theme.of(context).colorScheme;
    return ListView.separated(
      padding: const EdgeInsets.all(12),
      itemCount: client.subscriptions.length,
      separatorBuilder: (_, _) => const SizedBox(height: 12),
      itemBuilder: (context, index) {
        final sub = client.subscriptions[index];
        final count = client.profiles
            .where((p) => p.subscriptionId == sub.id)
            .length;
        final updating = client.updatingSubscriptions.contains(sub.id);
        final used = (sub.upload ?? 0) + (sub.download ?? 0);
        return MobileCard(
          key: ValueKey(sub.id),
          child: Padding(
            padding: const EdgeInsets.all(16),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Text(sub.title, style: Theme.of(context).textTheme.titleMedium),
                Text('Серверы · $count'),
                if (sub.lastUpdated != null)
                  Text('Обновлено ${arenaDate(sub.lastUpdated!.toLocal())}'),
                if (sub.upload != null || sub.download != null)
                  Text('${arenaBytes(used)} / ${arenaBytes(sub.total)}'),
                if (sub.expires != null)
                  Text('До ${arenaDate(sub.expires!.toLocal())}'),
                if (sub.error.isNotEmpty)
                  Text(sub.error, style: TextStyle(color: colors.error)),
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  title: const Text('Автообновление'),
                  subtitle: Text(
                    'Каждые ${sub.intervalMinutes} мин. в приложении',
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
                Wrap(
                  spacing: 8,
                  alignment: WrapAlignment.spaceBetween,
                  children: [
                    OutlinedButton(
                      onPressed: updating
                          ? null
                          : () => runMobileAction(
                              context,
                              () => client.updateSubscription(sub.id),
                            ),
                      child: Text(updating ? 'Обновление…' : 'Обновить'),
                    ),
                    IconButton(
                      tooltip: 'Удалить подписку',
                      icon: const ArenaGlyph('Trash2', size: 20),
                      onPressed:
                          updating ||
                              client.profileSelectionLocked ||
                              isActive(sub)
                          ? null
                          : () => remove(context, sub),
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
  });
  final String title;
  final String action;
  final VoidCallback onImport;

  @override
  Widget build(BuildContext context) => Center(
    child: SingleChildScrollView(
      padding: const EdgeInsets.all(20),
      child: Column(
        children: [
          Text(title, style: Theme.of(context).textTheme.titleLarge),
          const SizedBox(height: 16),
          FilledButton(onPressed: onImport, child: Text(action)),
        ],
      ),
    ),
  );
}
