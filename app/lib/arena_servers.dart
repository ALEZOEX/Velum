import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter/rendering.dart' show RenderAbstractViewport;

import 'client.dart';
import 'desktop_subscription_refresh.dart';
import 'arena_icons.dart';
import 'arena_style.dart';
import 'profile_numbers.dart';
import 'profile_title.dart';
import 'subscription_labels.dart';
import 'rotating_refresh.dart';
import 'server_transport.dart';

String serverSummary(int profiles, int subscriptions) {
  String count(int n, String one, String few, String many) {
    final word = switch ((n % 100, n % 10)) {
      (>= 11 && <= 14, _) => many,
      (_, 1) => one,
      (_, >= 2 && <= 4) => few,
      _ => many,
    };
    return '$n $word';
  }

  final servers = count(profiles, 'сервер', 'сервера', 'серверов');
  final sources = count(subscriptions, 'подписка', 'подписки', 'подписок');
  return '$servers · $sources';
}

class ArenaServers extends StatefulWidget {
  const ArenaServers({
    super.key,
    required this.client,
    required this.onImport,
    required this.onInspect,
    required this.onSubscriptions,
    this.onQr,
    this.initialSubscriptionId,
  });
  final VelumClient client;
  final VoidCallback onImport, onSubscriptions;
  final ValueChanged<int> onInspect;
  final VoidCallback? onQr;
  final String? initialSubscriptionId;
  @override
  State<ArenaServers> createState() => _ArenaServersState();
}

class _ArenaServersState extends State<ArenaServers> {
  static const _rowExtent = 72.0;
  static const _sortOptions = {
    'none': 'Исходный порядок',
    'ping': 'По задержке TCP',
    'name': 'По имени',
  };
  GlobalKey _selectedHeader = GlobalKey();
  (String?, bool)? _headerGroup;
  final search = TextEditingController();
  final searchFocus = FocusNode();
  final scroll = ScrollController();
  final details = Expando<_ServerDetails>();
  ShortcutRegistryEntry? findShortcut;
  String filter = 'Все', sort = 'none';
  late String? subscriptionId = widget.initialSubscriptionId;
  String? transport;
  final collapsed = <String>{};
  final collapsedResults = <String>{};
  VelumClient get client => widget.client;
  bool _probing = false, _activating = false;
  bool get _checking => _probing || client.pinging;
  String? _probeGroup;
  Expando<bool>? _measured;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    // Keyboard navigation can leave focus on the dock outside this widget.
    // Yield Ctrl+F while a dialog covers the server list.
    if (ModalRoute.isCurrentOf(context) == false) {
      findShortcut?.dispose();
      findShortcut = null;
    } else {
      findShortcut ??= ShortcutRegistry.of(context).addAll({
        const SingleActivator(LogicalKeyboardKey.keyF, control: true):
            VoidCallbackIntent(_focusSearch),
        const SingleActivator(LogicalKeyboardKey.keyJ, control: true):
            VoidCallbackIntent(_showSelected),
      });
    }
  }

  @override
  void dispose() {
    findShortcut?.dispose();
    search.dispose();
    searchFocus.dispose();
    scroll.dispose();
    super.dispose();
  }

  bool get _hasSelection =>
      client.selected >= 0 &&
      client.selected < client.profiles.length &&
      !client.activeProfileMismatch;

  String? get _selectedSource => _hasSelection
      ? client.profiles[client.selected].subscriptionId ?? 'standalone'
      : null;

  int _selectedRow = -1;

  void _showSelected() {
    final source = _selectedSource;
    if (source == null) return;
    searchFocus.unfocus();
    setState(() {
      if (_selectedRow < 0) {
        _clearFilters();
      }
      collapsed.remove(source);
      collapsedResults.remove(source);
    });
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !scroll.hasClients || _selectedRow < 0) return;
      // The group header is laid out even when the lazy row is far offscreen.
      final header =
          _selectedHeader.currentContext?.findRenderObject() as RenderBox?;
      if (header == null) return;
      final start = RenderAbstractViewport.of(header)
          .getOffsetToReveal(header, 0)
          .offset;
      final position = scroll.position;
      final center =
          start + header.size.height + (_selectedRow + .5) * _rowExtent;
      scroll.jumpTo(
        (center - position.viewportDimension / 2).clamp(
          position.minScrollExtent,
          position.maxScrollExtent,
        ),
      );
    });
  }

  void _focusSearch() {
    scroll.jumpTo(0);
    searchFocus.requestFocus();
    search.selection = TextSelection(
      baseOffset: 0,
      extentOffset: search.text.length,
    );
  }

  void _clearSearch() {
    search.clear();
    setState(collapsedResults.clear);
    _focusSearch();
  }

  void _clearFilters() {
    filter = 'Все';
    subscriptionId = null;
    transport = null;
    search.clear();
    collapsedResults.clear();
  }

  void _resetFilters() {
    setState(_clearFilters);
    _focusSearch();
  }

  Widget _filterSummary(List<(int, Profile)> list, bool filtering) {
    final addresses = <(String, int)>{};
    var profiles = 0;
    for (final (_, profile) in list) {
      final target = _details(profile).tcpTarget;
      if (target == null) continue;
      addresses.add(target);
      profiles++;
    }
    return Row(
      children: [
        Expanded(
          child: Tooltip(
            message:
                'Уникальные пары адреса и порта в текущем списке. '
                'Каждый TCP-профиль проверяется отдельно.',
            child: Text(
              'TCP · профилей $profiles · адресов ${addresses.length}',
              style: TextStyle(
                fontSize: 12,
                color: Theme.of(context).colorScheme.onSurfaceVariant,
              ),
            ),
          ),
        ),
        if (filtering)
          TextButton(
            onPressed: _resetFilters,
            child: const Text(
              'Сбросить фильтры',
              style: TextStyle(fontSize: 12),
            ),
          ),
      ],
    );
  }

  // Profiles are immutable. Reuse decoded fields across keystrokes and
  // status updates, without retaining removed subscription entries.
  _ServerDetails _details(Profile profile) =>
      details[profile] ??= _ServerDetails.fromProfile(profile);

  Widget _sortMenu(ColorScheme colors) => SizedBox.square(
    dimension: 36,
    child: PopupMenuButton<String>(
      tooltip: 'Сортировка · ${_sortOptions[sort]}',
      style: arenaSmallButtonStyle(colors, acid: sort != 'none'),
      icon: const ArenaGlyph('ArrowDownUp'),
      padding: EdgeInsets.zero,
      onSelected: (order) {
        if (order == sort) return;
        if (scroll.hasClients) scroll.jumpTo(0);
        setState(() => sort = order);
      },
      itemBuilder: (_) => [
        for (final option in _sortOptions.entries)
          CheckedPopupMenuItem(
            value: option.key,
            checked: option.key == sort,
            child: Text(option.value),
          ),
      ],
    ),
  );

  Widget _transportMenu(ColorScheme colors) => PopupMenuButton<String>(
    tooltip: 'Фильтр по транспорту',
    onSelected: (value) {
      scroll.jumpTo(0);
      setState(() {
        transport = value.isEmpty ? null : value;
        collapsedResults.clear();
      });
    },
    itemBuilder: (_) {
      final options = {
        for (final profile in client.profiles) _details(profile).transport,
        ?transport,
      }.toList()..sort();
      return [
        for (final value in ['', ...options])
          CheckedPopupMenuItem(
            value: value,
            checked: value == (transport ?? ''),
            child: Text(value.isEmpty ? 'Все транспорты' : value),
          ),
      ];
    },
    child: Semantics(
      button: true,
      excludeSemantics: true,
      label: transport ?? 'Все транспорты',
      child: Chip(
        label: Text(
          transport ?? 'Транспорт',
          style: const TextStyle(fontSize: 12),
        ),
        avatar: Icon(
          Icons.arrow_drop_down,
          size: 16,
          color: transport == null ? colors.onSurface : colors.onPrimary,
        ),
        backgroundColor: transport == null ? null : colors.primary,
        labelStyle: TextStyle(
          color: transport == null ? colors.onSurface : colors.onPrimary,
        ),
        materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
        visualDensity: VisualDensity.compact,
      ),
    ),
  );

  int? _currentIndex(Profile profile) {
    final index = client.indexOf(profile);
    if (index < 0 || client.profiles[index].uri != profile.uri) return null;
    return index;
  }

  Future<void> _activate(Profile profile) async {
    final index = _currentIndex(profile);
    if (_activating ||
        index == null ||
        client.profileSelectionLocked ||
        (index == client.selected && !client.activeProfileMismatch)) {
      return;
    }
    setState(() => _activating = true);
    try {
      await act(() => client.activateProfile(index), switching: client.running);
    } finally {
      if (mounted) setState(() => _activating = false);
    }
  }

  Future<void> _probe(List<(int, Profile)> entries, String? group) async {
    if (_checking || _activating) return;
    final owner = client;
    final indices = <int>[];
    final before = <String, Profile>{};
    for (final (index, profile) in entries) {
      // A subscription can replace a row between layout and the click.
      if (index < owner.profiles.length &&
          identical(owner.profiles[index], profile) &&
          profile.tcpProbeSupported) {
        indices.add(index);
        before[profile.id] = profile;
      }
    }
    if (indices.isEmpty) return;
    setState(() {
      _probing = true;
      _probeGroup = group;
      _measured = null;
    });
    try {
      await owner.pingProfiles(indices);
      if (!mounted || owner != client) return;
      // Only offer fresh results from this batch. Replacing a profile
      // invalidates its result without retaining removed subscription data.
      final measured = Expando<bool>();
      for (final profile in owner.profiles) {
        final old = before[profile.id];
        if (old != null &&
            old.subscriptionId == profile.subscriptionId &&
            old.uri == profile.uri &&
            profile.lastChecked != null &&
            profile.lastChecked != old.lastChecked) {
          measured[profile] = true;
        }
      }
      _measured = measured;
    } finally {
      if (mounted) setState(() => _probing = false);
    }
  }

  Widget _probeButton(List<(int, Profile)> entries, {String? group}) {
    final supported = entries.any((e) => e.$2.tcpProbeSupported);
    final tooltip = _checking
        ? 'Идёт проверка TCP'
        : !supported
        ? entries.isEmpty
              ? 'Нет серверов для проверки TCP'
              : 'Серверы используют UDP и пропускаются при проверке TCP'
        : group == null
        ? 'Проверить TCP в текущем списке'
        : 'Проверить TCP в группе';
    final onTap = !supported || _checking || _activating
        ? null
        : () => act(() => _probe(entries, group));
    return group == null
        ? arenaSmallButton('Zap', tooltip, onTap, acid: onTap != null)
        : _roundButton('Zap', tooltip, onTap, highlighted: onTap != null);
  }

  Widget _probeSummary(
    List<(int, Profile)> entries,
    Map<Profile, int> numbers,
  ) {
    if (_checking) {
      return const Padding(
        padding: EdgeInsets.symmetric(vertical: 8),
        child: LinearProgressIndicator(semanticsLabel: 'Проверяем TCP'),
      );
    }
    final measured = _measured;
    final checked = measured == null
        ? const <(int, Profile)>[]
        : entries.where((e) => measured[e.$2] == true).toList();
    if (checked.isEmpty) {
      if (_probeGroup == null &&
          sort == 'ping' &&
          entries.any((e) => e.$2.tcpProbeSupported) &&
          !entries.any(
            (e) => e.$2.tcpProbeSupported && e.$2.latencyMs != null,
          )) {
        return Align(
          alignment: AlignmentDirectional.centerStart,
          child: TextButton.icon(
            onPressed: _activating
                ? null
                : () => act(() => _probe(entries, null)),
            icon: const ArenaGlyph('Zap'),
            label: const Text('Проверить задержку TCP'),
          ),
        );
      }
      return const SizedBox.shrink();
    }
    final answered = checked.where((e) => e.$2.latencyMs != null).toList();
    if (answered.isEmpty) {
      return const Text('TCP · нет ответов', style: TextStyle(fontSize: 12));
    }
    final (index, best) = answered.reduce((a, b) {
      final order = a.$2.latencyMs!.compareTo(b.$2.latencyMs!);
      if (order != 0) return order < 0 ? a : b;
      return b.$1 == client.selected ? b : a;
    });
    final selected = index == client.selected && !client.activeProfileMismatch;
    final running = client.running;
    return Row(
      children: [
        Expanded(
          child: Text(
            'Лучший пинг TCP · ${best.latencyMs} мс · ${numberedProfileTitle(best, numbers)}',
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            style: const TextStyle(fontSize: 12),
          ),
        ),
        TextButton(
          onPressed: selected || _activating || client.profileSelectionLocked
              ? null
              : () {
                  if (!_checking &&
                      running == client.running &&
                      index < client.profiles.length &&
                      identical(client.profiles[index], best)) {
                    _activate(best);
                  }
                },
          child: Text(
            selected
                ? 'Выбран'
                : running
                ? 'Переключиться'
                : 'Выбрать',
          ),
        ),
      ],
    );
  }

  Future<void> act(Future<void> Function() fn, {bool switching = false}) async {
    try {
      await fn();
      // Connection commands report daemon errors through the client.
      if (mounted && switching && client.message.isNotEmpty) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text(client.message)));
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              e is FormatException ? e.message : 'Действие не выполнено.',
            ),
          ),
        );
      }
    }
  }

  @override
  Widget build(BuildContext context) => AnimatedBuilder(
    animation: client,
    builder: (context, _) {
      final colors = Theme.of(context).colorScheme;
      final numbers = duplicateProfileNumbers(client.profiles);
      final query = search.text.trim().toLowerCase();
      final terms = query.isEmpty ? <String>[] : query.split(RegExp(r'\s+'));
      final filtering =
          subscriptionId != null ||
          terms.isNotEmpty ||
          filter != 'Все' ||
          transport != null;
      final folded = filtering ? collapsedResults : collapsed;
      final list = client.profiles.indexed.where((entry) {
        final profile = entry.$2;
        if (subscriptionId != null &&
            profile.subscriptionId != subscriptionId) {
          return false;
        }
        if (filter != 'Все' &&
            !(filter == 'Избранное'
                ? profile.favorite
                : profile.protocol == filter)) {
          return false;
        }
        if (transport != null && _details(profile).transport != transport) {
          return false;
        }
        return terms.isEmpty ||
            terms.every(
              (term) =>
                  _details(profile).searchText.contains(term) ||
                  numbers.containsKey(profile) &&
                      term == '№${numbers[profile]}',
            );
      }).toList();
      int tcpTime(Profile profile) =>
          profile.tcpProbeSupported ? profile.latencyMs ?? 999999 : 999999;
      if (sort != 'none') {
        list.sort((a, b) {
          final order = sort == 'name'
              ? safeProfileTitle(a.$2).compareTo(safeProfileTitle(b.$2))
              : tcpTime(a.$2).compareTo(tcpTime(b.$2));
          return order != 0 ? order : a.$1.compareTo(b.$1);
        });
      }
      final groups = <(String, String, List<(int, Profile)>)>[
        for (final (sub, label) in labeledSubscriptions(client.subscriptions))
          (
            sub.id,
            label,
            list.where((e) => e.$2.subscriptionId == sub.id).toList(),
          ),
        if (client.profiles.any((p) => p.subscriptionId == null))
          (
            'standalone',
            'Мои серверы',
            list.where((e) => e.$2.subscriptionId == null).toList(),
          ),
      ];
      _selectedRow = -1;
      final source = _selectedSource;
      // Filtered and full groups have separate semantics subtrees. Never
      // reparent a header across those subtrees during a filter change.
      if (_headerGroup != (source, filtering)) {
        _headerGroup = (source, filtering);
        _selectedHeader = GlobalKey();
      }
      if (source != null) {
        for (final group in groups) {
          if (group.$1 == source) {
            _selectedRow = group.$3.indexWhere(
              (entry) => entry.$1 == client.selected,
            );
            break;
          }
        }
      }
      final result =
          terms.isNotEmpty &&
              list.length == 1 &&
              !folded.contains(list.single.$2.subscriptionId ?? 'standalone') &&
              !client.profileSelectionLocked &&
              (list.single.$1 != client.selected ||
                  client.activeProfileMismatch)
          ? list.single.$2
          : null;
      return _viewport(
        header: [
          Row(
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Text(
                      'Серверы',
                      style: TextStyle(
                        fontSize: 20,
                        fontWeight: FontWeight.w800,
                      ),
                    ),
                    Text(
                      filtering
                          ? 'Найдено ${list.length} из ${client.profiles.length}'
                          : serverSummary(
                              client.profiles.length,
                              client.subscriptions.length,
                            ),
                      style: TextStyle(
                        fontSize: 12,
                        color: colors.onSurfaceVariant,
                      ),
                    ),
                  ],
                ),
              ),
              if (client.profiles.isNotEmpty) _sortMenu(colors),
              const SizedBox(width: 6),
              arenaSmallButton(
                'RefreshCw',
                'Обновить все подписки',
                client.busy ? null : () => act(client.updateAllSubscriptions),
              ),
              const SizedBox(width: 6),
              _probeButton(list),
              const SizedBox(width: 6),
              arenaSmallButton(
                'Plus',
                'Добавить провайдера или сервер',
                widget.onImport,
                acid: true,
              ),
            ],
          ),
          const SizedBox(height: 14),
          Row(
            children: [
              Expanded(
                child: SizedBox(
                  height: 38,
                  child: TextField(
                    controller: search,
                    focusNode: searchFocus,
                    textInputAction: TextInputAction.search,
                    onChanged: (_) {
                      scroll.jumpTo(0);
                      setState(collapsedResults.clear);
                    },
                    onSubmitted: (value) {
                      if (result != null &&
                          value.trim().toLowerCase() == query) {
                        _activate(result);
                      }
                    },
                    style: const TextStyle(fontSize: 12),
                    decoration: InputDecoration(
                      hintText: 'Поиск серверов...',
                      suffixIcon: search.text.isEmpty
                          ? null
                          : IconButton(
                              tooltip: 'Очистить поиск',
                              padding: EdgeInsets.zero,
                              onPressed: _clearSearch,
                              icon: const ArenaGlyph('X'),
                            ),
                      prefixIconConstraints: const BoxConstraints.tightFor(
                        width: 40,
                        height: 38,
                      ),
                      prefixIcon: const Padding(
                        padding: EdgeInsets.all(11),
                        child: ArenaGlyph('Search'),
                      ),
                      isDense: true,
                      contentPadding: const EdgeInsets.symmetric(
                        horizontal: 14,
                        vertical: 10,
                      ),
                    ),
                  ),
                ),
              ),
              if (_hasSelection)
                arenaLabeledIconButton(
                  label: _selectedRow < 0
                      ? 'К выбранному серверу (Ctrl+J) — сбросить фильтры'
                      : 'К выбранному серверу (Ctrl+J)',
                  onPressed: _showSelected,
                  icon: const Icon(Icons.my_location, size: 18),
                ),
            ],
          ),
          if (client.profiles.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(top: 12, bottom: 4),
              child: SingleChildScrollView(
                scrollDirection: Axis.horizontal,
                child: Row(
                  children: [
                    _transportMenu(colors),
                    const SizedBox(width: 6),
                    for (final value in [
                      'Все',
                      'Избранное',
                      'VLESS',
                      'HYSTERIA2',
                      'TROJAN',
                      'VMESS',
                      'SS',
                      'SOCKS5',
                    ])
                      Padding(
                        padding: const EdgeInsets.only(right: 6),
                        child: ChoiceChip(
                          label: Text(
                            value,
                            style: const TextStyle(fontSize: 12),
                          ),
                          selected: filter == value,
                          onSelected: (_) => setState(() {
                            filter = value;
                            collapsedResults.clear();
                          }),
                          showCheckmark: false,
                          materialTapTargetSize:
                              MaterialTapTargetSize.shrinkWrap,
                          selectedColor: colors.primary,
                          labelStyle: TextStyle(
                            color: filter == value
                                ? colors.onPrimary
                                : colors.onSurface,
                          ),
                          padding: const EdgeInsets.symmetric(
                            horizontal: 8,
                            vertical: 0,
                          ),
                          visualDensity: VisualDensity.compact,
                        ),
                      ),
                  ],
                ),
              ),
            ),
          if (client.profiles.isNotEmpty || filtering)
            _filterSummary(list, filtering),
          if (_probeGroup == null) _probeSummary(list, numbers),
          if (client.profiles.isEmpty)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 80),
              child: Column(
                children: [
                  ArenaGlyph(
                    'FolderOpen',
                    size: 80,
                    color: colors.secondary.withValues(alpha: .22),
                  ),
                  const SizedBox(height: 12),
                  const Text(
                    'Нет серверов',
                    style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold),
                  ),
                  const SizedBox(height: 4),
                  Text(
                    'Вставьте ссылку на подписку или\nконфигурацию сервера',
                    textAlign: TextAlign.center,
                    style: TextStyle(
                      fontSize: 12,
                      color: colors.onSurfaceVariant,
                    ),
                  ),
                ],
              ),
            ),
          if (client.profiles.isNotEmpty && list.isEmpty)
            const Padding(
              padding: EdgeInsets.only(top: 18),
              child: Text('Серверы не найдены'),
            ),
          if (result != null)
            Text(
              client.running
                  ? 'Enter — переключить сервер'
                  : 'Enter — выбрать сервер',
              style: TextStyle(fontSize: 12, color: colors.onSurfaceVariant),
            ),
        ],
        groups: [
          for (final group in groups)
            if (group.$3.isNotEmpty || !filtering)
              // Keep each lazy group in its own accessibility subtree. When
              // leaving filtered results a visible group can move completely
              // out of the viewport, including its selected row.
              SliverSemantics(
                key: ValueKey((group.$1, filtering)),
                container: true,
                explicitChildNodes: true,
                sliver: _group(group, folded, numbers),
              ),
        ],
        footer: [
          const SizedBox(height: 16),
          Row(
            children: [
              Expanded(
                child: _footerButton(
                  'Добавить',
                  'Plus',
                  widget.onImport,
                  primary: true,
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: _footerButton(
                  'Вставить',
                  'ClipboardPaste',
                  () => act(() async {
                    final text = await Clipboard.getData('text/plain');
                    if (text?.text?.trim().isNotEmpty ?? false) {
                      await client.importText(text!.text!);
                    }
                  }),
                ),
              ),
              const SizedBox(width: 10),
              SizedBox(
                width: 44,
                child: _footerButton(
                  '',
                  'ScanLine',
                  widget.onQr ??
                      () => ScaffoldMessenger.of(context).showSnackBar(
                        const SnackBar(
                          content: Text(
                            'Сканирование QR пока недоступно в этой сборке',
                          ),
                        ),
                      ),
                ),
              ),
            ],
          ),
        ],
      );
    },
  );

  Widget _viewport({
    required List<Widget> header,
    required List<Widget> groups,
    required List<Widget> footer,
  }) => Center(
    child: ConstrainedBox(
      constraints: const BoxConstraints(maxWidth: 760),
      child: CallbackShortcuts(
        bindings: {
          if (search.text.isNotEmpty)
            const SingleActivator(LogicalKeyboardKey.escape): _clearSearch,
        },
        child: CustomScrollView(
          controller: scroll,
          slivers: [
            SliverToBoxAdapter(
              child: Padding(
                padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: header,
                ),
              ),
            ),
            ...groups,
            SliverToBoxAdapter(
              child: Padding(
                padding: const EdgeInsets.fromLTRB(16, 0, 16, 112),
                child: Column(children: footer),
              ),
            ),
          ],
        ),
      ),
    ),
  );

  Widget _group(
    (String, String, List<(int, Profile)>) group,
    Set<String> folded,
    Map<Profile, int> numbers,
  ) {
    final colors = Theme.of(context).colorScheme;
    final owner = client;
    final initialFilter = subscriptionId;
    final matching = client.subscriptions.where((sub) => sub.id == group.$1);
    final sub = matching.isEmpty ? null : matching.first;
    final used = sub?.usedBytes;
    final total = sub?.total;
    final closed = folded.contains(group.$1);
    final header = Column(
      key: _selectedSource == group.$1 ? _selectedHeader : null,
      children: [
        Row(
          children: [
            Expanded(
              child: Semantics(
                button: true,
                expanded: !closed,
                child: InkWell(
                  onTap: () => setState(() {
                    if (!folded.add(group.$1)) {
                      folded.remove(group.$1);
                    }
                  }),
                  child: Row(
                    children: [
                      ArenaGlyph(
                        closed ? 'ChevronRight' : 'ChevronDown',
                        size: 16,
                        color: colors.secondary,
                      ),
                      const SizedBox(width: 8),
                      Flexible(
                        child: Text(
                          group.$2,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            fontSize: 14,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                      ),
                      const SizedBox(width: 8),
                      Container(
                        height: 20,
                        constraints: const BoxConstraints(minWidth: 20),
                        padding: const EdgeInsets.symmetric(horizontal: 6),
                        alignment: Alignment.center,
                        decoration: BoxDecoration(
                          color: colors.primary.withValues(alpha: .18),
                          borderRadius: BorderRadius.circular(20),
                        ),
                        child: Text(
                          '${group.$3.length}',
                          style: TextStyle(
                            color: colors.primary,
                            fontSize: 10,
                            fontWeight: FontWeight.w800,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
            if (sub != null) ...[
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                decoration: BoxDecoration(
                  color: colors.overlayInk.withValues(alpha: .05),
                  border: Border.all(
                    color: colors.overlayInk.withValues(alpha: .10),
                  ),
                  borderRadius: BorderRadius.circular(20),
                ),
                child: Text(
                  sub.autoUpdate
                      ? subscriptionIntervalLabel(sub.intervalMinutes, compact: true)
                      : 'Вручную',
                  style: TextStyle(
                    fontSize: 10,
                    color: colors.onSurfaceVariant,
                  ),
                ),
              ),
              const SizedBox(width: 6),
              _roundButton(
                'RefreshCw',
                'Обновить подписку',
                client.updatingSubscriptions.contains(sub.id)
                    ? null
                    : () => act(
                        () => refreshDesktopSubscription(
                          context,
                          client,
                          sub,
                          stillVisible: () =>
                              owner == client &&
                              initialFilter == subscriptionId,
                        ),
                      ),
                rotating: client.updatingSubscriptions.contains(sub.id),
              ),
              const SizedBox(width: 6),
            ],
            _probeButton(group.$3, group: group.$1),
            const SizedBox(width: 6),
            _roundButton(
              'Settings',
              'Настройки подписок',
              widget.onSubscriptions,
            ),
          ],
        ),
        if (_probeGroup == group.$1) _probeSummary(group.$3, numbers),
        if (total != null && total > 0)
          Padding(
            padding: const EdgeInsets.only(top: 10, bottom: 4),
            child: Row(
              children: [
                Text(
                  used == null
                      ? 'Лимит · ${_bytes(total)}'
                      : '${_bytes(used)} / ${_bytes(total)}',
                  style: TextStyle(
                    fontSize: 10,
                    color: colors.onSurfaceVariant,
                  ),
                ),
                const Spacer(),
                if (used != null)
                  Text(
                    '${(used / total * 100).round()}%',
                    style: TextStyle(
                      fontSize: 10,
                      color: colors.onSurfaceVariant,
                    ),
                  ),
              ],
            ),
          ),
        if (!closed) const SizedBox(height: 4),
      ],
    );
    return SliverPadding(
      padding: const EdgeInsets.fromLTRB(16, 14, 16, 0),
      sliver: DecoratedSliver(
        decoration: BoxDecoration(
          color: colors.panel,
          borderRadius: BorderRadius.circular(24),
          border: Border.all(color: const Color(0x38a855f7)),
        ),
        sliver: SliverPadding(
          padding: const EdgeInsets.all(17),
          sliver: SliverMainAxisGroup(
            slivers: [
              SliverToBoxAdapter(child: header),
              if (!closed)
                SliverFixedExtentList.builder(
                  itemExtent: _rowExtent,
                  itemCount: group.$3.length,
                  itemBuilder: (_, index) {
                    final entry = group.$3[index];
                    return Padding(
                      key: ValueKey(entry.$2.id),
                      padding: const EdgeInsets.only(top: 8),
                      child: _serverRow(entry, numbers),
                    );
                  },
                ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _roundButton(
    String icon,
    String tooltip,
    VoidCallback? callback, {
    bool highlighted = false,
    bool rotating = false,
  }) => SizedBox(
    width: 32,
    height: 32,
    child: IconButton(
      tooltip: tooltip,
      onPressed: callback,
      padding: EdgeInsets.zero,
      style: IconButton.styleFrom(
        backgroundColor: Theme.of(context).colorScheme.overlayInk
            .withValues(alpha: .05),
        side: BorderSide(
          color: Theme.of(context).colorScheme.overlayInk
              .withValues(alpha: .10),
        ),
      ),
      icon: RotatingRefresh(
        active: rotating,
        child: ArenaGlyph(
          icon,
          size: 14,
          color: highlighted
              ? Theme.of(context).colorScheme.primary
              : Theme.of(context).colorScheme.onSurface,
        ),
      ),
    ),
  );
  Widget _serverRow((int, Profile) entry, Map<Profile, int> numbers) {
    final colors = Theme.of(context).colorScheme;
    final profile = entry.$2;
    final chosen = entry.$1 == client.selected && !client.activeProfileMismatch;
    final protocol = profile.protocol;
    final badgeColor = switch (protocol) {
      'HYSTERIA2' => colors.isDark ? const Color(0xffe9d5ff) : colors.secondary,
      'TROJAN' =>
        colors.isDark ? const Color(0xff7dd3fc) : const Color(0xff004269),
      'AMNEZIAWG' =>
        colors.isDark ? const Color(0xff6ee7b7) : const Color(0xff004b34),
      _ => colors.primary,
    };
    final info = _details(profile);
    final selectable = !client.profileSelectionLocked && !chosen;
    final row = Container(
      height: 64,
      decoration: BoxDecoration(
        gradient: chosen
            ? LinearGradient(
                colors: [
                  const Color(0xffa855f7).withValues(alpha: .20),
                  colors.primary.withValues(alpha: .10),
                ],
              )
            : null,
        color: chosen
            ? null
            : colors.isDark
            ? const Color(0xcc0d061a)
            : colors.surface,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(
          color: chosen
              ? colors.primary.withValues(alpha: .45)
              : colors.isDark
              ? const Color(0x12ffffff)
              : colors.outlineVariant,
        ),
      ),
      child: Material(
        type: MaterialType.transparency,
        child: InkWell(
          borderRadius: BorderRadius.circular(16),
          onTap: selectable ? () => _activate(profile) : null,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12),
            child: Row(
              children: [
                if (MediaQuery.sizeOf(context).width >= 400) ...[
                  Container(
                    width: 40,
                    height: 40,
                    decoration: BoxDecoration(
                      color: colors.isDark
                          ? const Color(0xff180c30)
                          : colors.surfaceContainerLowest,
                      borderRadius: BorderRadius.circular(12),
                      border: Border.all(
                        color: chosen
                            ? colors.primary.withValues(alpha: .40)
                            : const Color(0x24a855f7),
                      ),
                    ),
                    child: Center(child: _flag(safeProfileTitle(profile))),
                  ),
                  const SizedBox(width: 12),
                ],
                Expanded(
                  child: Column(
                    mainAxisAlignment: MainAxisAlignment.center,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        numberedProfileTitle(profile, numbers),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          fontSize: 14,
                          height: 1.25,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                      const SizedBox(height: 3),
                      Row(
                        children: [
                          Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 5,
                              vertical: 2,
                            ),
                            decoration: BoxDecoration(
                              color: badgeColor.withValues(
                                alpha: colors.isDark ? .18 : .08,
                              ),
                              borderRadius: BorderRadius.circular(6),
                            ),
                            child: Text(
                              protocol,
                              style: TextStyle(
                                fontSize: 10,
                                height: 1,
                                fontWeight: FontWeight.w800,
                                color: badgeColor,
                              ),
                            ),
                          ),
                          const SizedBox(width: 6),
                          Expanded(
                            child: Tooltip(
                              message: info.label,
                              child: Text(
                                '· ${info.label}',
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  fontSize: 10,
                                  color: colors.onSurfaceVariant,
                                ),
                              ),
                            ),
                          ),
                        ],
                      ),
                    ],
                  ),
                ),
                const SizedBox(width: 8),
                if (profile.latencyMs != null && profile.tcpProbeSupported)
                  Text(
                    '${profile.latencyMs} мс',
                    style: TextStyle(
                      fontSize: 11,
                      fontWeight: FontWeight.w700,
                      color: client.state == 'running' && chosen
                          ? colors.primary
                          : colors.isDark
                          ? colors.onSurfaceVariant.withValues(alpha: .75)
                          : colors.onSurfaceVariant,
                    ),
                  ),
                SizedBox(
                  width: 32,
                  height: 32,
                  child: IconButton(
                    tooltip: profile.favorite
                        ? 'Убрать из избранного'
                        : 'В избранное',
                    padding: EdgeInsets.zero,
                    onPressed: client.busy
                        ? null
                        : () {
                            final index = _currentIndex(profile);
                            if (index != null) {
                              act(() => client.toggleFavorite(index));
                            }
                          },
                    icon: profile.favorite
                        ? Icon(
                            Icons.star,
                            size: 16,
                            color: colors.isDark
                                ? const Color(0xfffacc15)
                                : colors.warningInk,
                          )
                        : ArenaGlyph(
                            'Star',
                            size: 16,
                            color: colors.onSurfaceVariant,
                          ),
                  ),
                ),
                SizedBox(
                  width: 32,
                  height: 32,
                  child: IconButton(
                    tooltip: 'Параметры сервера и QR',
                    padding: EdgeInsets.zero,
                    onPressed: () {
                      final index = _currentIndex(profile);
                      if (index != null) widget.onInspect(index);
                    },
                    icon: ArenaGlyph(
                      'MoreHorizontal',
                      size: 16,
                      color: colors.onSurfaceVariant,
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
    return Semantics(
      button: true,
      selected: chosen,
      enabled: selectable,
      child: row,
    );
  }

  Widget _footerButton(
    String title,
    String glyph,
    VoidCallback callback, {
    bool primary = false,
  }) {
    final colors = Theme.of(context).colorScheme;
    return Container(
      height: 42,
      decoration: BoxDecoration(
        gradient: primary
            ? LinearGradient(
                colors: [
                  const Color(0xffa855f7).withValues(alpha: .22),
                  colors.primary.withValues(alpha: .14),
                ],
              )
            : null,
        color: primary
            ? null
            : colors.isDark
            ? const Color(0xcc170c2e)
            : colors.surfaceContainerLowest,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(
          color: primary
              ? colors.primary.withValues(alpha: .40)
              : const Color(0x38a855f7),
        ),
      ),
      child: TextButton(
        onPressed: callback,
        style: TextButton.styleFrom(
          padding: EdgeInsets.zero,
          foregroundColor: primary ? colors.primary : colors.onSurface,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(16),
          ),
        ),
        child: Row(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            ArenaGlyph(glyph, size: 16),
            if (title.isNotEmpty) ...[
              const SizedBox(width: 8),
              Text(
                title,
                style: const TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w700,
                ),
              ),
            ],
          ],
        ),
      ),
    );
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
    if (country.isEmpty) {
      return ArenaGlyph(
        'Globe',
        size: 20,
        color: Theme.of(context).colorScheme.secondary,
      );
    }
    return ClipRRect(
      borderRadius: BorderRadius.circular(2),
      child: CustomPaint(
        size: const Size(22, 16),
        painter: _FlagPainter(country),
      ),
    );
  }
}

class _ServerDetails {
  const _ServerDetails(
    this.transport,
    this.label,
    this.searchText,
    this.tcpTarget,
  );

  final String transport;
  final String label;
  final String searchText;
  final (String, int)? tcpTarget;

  factory _ServerDetails.fromProfile(Profile profile) {
    final protocol = profile.protocol;
    final sni = profile.sni;
    final info = serverTransport(profile);
    final parts = [
      info.name == 'Другой' ? 'Неизвестный транспорт' : info.name,
      ...info.security,
      if (sni.isNotEmpty) 'SNI: $sni',
    ];
    final server = profile.server;
    final port = profile.port;
    final host = server.contains(':') ? '[$server]' : server;
    final label = parts.join(' · ');
    return _ServerDetails(
      info.name,
      label,
      '${safeProfileTitle(profile)} $host:$port $protocol $label'.toLowerCase(),
      profile.tcpProbeSupported
          ? (server.contains(':') ? server : server.toLowerCase(), port)
          : null,
    );
  }
}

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

String _bytes(int value) => value >= 1024 * 1024 * 1024
    ? '${(value / 1024 / 1024 / 1024).toStringAsFixed(value % (1024 * 1024 * 1024) == 0 ? 0 : 1)} ГБ'
    : value >= 1024 * 1024
    ? '${(value / 1024 / 1024).toStringAsFixed(1)} МБ'
    : '${(value / 1024).toStringAsFixed(0)} КБ';
