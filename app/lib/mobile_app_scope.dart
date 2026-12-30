import 'package:flutter/foundation.dart' show mapEquals;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

typedef SubscriptionScopeSave = Future<void> Function(
  String mode,
  Map<String, String> identities,
);

/// Local OS policy. Neither the package inventory nor the selection is sent
/// to the network engine or included in a portable routing profile.
class MobileAppScope extends StatefulWidget {
  const MobileAppScope({super.key})
    : initialMode = 'all',
      initialIdentities = const {},
      onSave = null;

  const MobileAppScope.forSubscription({
    super.key,
    required this.initialMode,
    required this.initialIdentities,
    required SubscriptionScopeSave this.onSave,
  });

  final String initialMode;
  final Map<String, String> initialIdentities;
  final SubscriptionScopeSave? onSave;

  @override
  State<MobileAppScope> createState() => _MobileAppScopeState();
}

typedef _App = ({String name, String label, String id});

enum _Filter { all, selected, unavailable }

class _MobileAppScopeState extends State<MobileAppScope> {
  static const channel = MethodChannel('app.velum/apps');
  bool get forSubscription => widget.onSave != null;
  Map<String, String> get choices => forSubscription
      ? const {'all': 'Обход', 'except': 'Напрямую', 'only': 'Выбранные'}
      : globalChoices;
  static const globalChoices = {
    'all': 'Все приложения',
    'only': 'Только выбранные',
    'except': 'Все, кроме выбранных',
  };
  static const limit = 128;

  // Changing the mode must neither erase work nor invert the same packages.
  // Only the active mode's selection is ever written to Android.
  // Keep the identity the user actually checked, including across refreshes.
  final drafts = {'only': <String, String>{}, 'except': <String, String>{}};
  String? savedMode;
  Map<String, String> savedSelection = const {};
  Map<String, String> get selected => drafts[mode] ?? const {};
  bool get changed =>
      mode != savedMode ||
      drafts.entries.any(
        (entry) => !mapEquals(
          entry.value,
          entry.key == savedMode ? savedSelection : const <String, String>{},
        ),
      );

  final scroll = ScrollController();
  final settings = GlobalKey();
  final searchHeader = GlobalKey();
  final filters = GlobalKey();
  Map<String, _App> apps = {};
  Iterable<String> get unavailable =>
      selected.keys.where((name) => apps[name]?.id != selected[name]);
  String? mode;
  final searchField = TextEditingController();
  var filter = _Filter.all;
  bool get onlySelected => filter == _Filter.selected;
  String? error;
  bool loading = false;
  bool needsRefresh = false;
  bool saving = false;

  @override
  void initState() {
    super.initState();
    load();
  }

  @override
  void dispose() {
    scroll.dispose();
    searchField.dispose();
    super.dispose();
  }

  Future<void> load() async {
    if (loading || saving) return;
    setState(() {
      loading = true;
      error = null;
    });
    try {
      final result = await channel.invokeMapMethod<String, dynamic>('list');
      if (!mounted) return;
      final rows = (result!['apps'] as List)
          .map(
            (a) => (
              name: a['name'] as String,
              label: a['label'] as String,
              id: a['id'] as String,
            ),
          )
          .toList();
      final nextMode = forSubscription
          ? widget.initialMode
          : result['mode'] as String;
      final names = forSubscription
          ? widget.initialIdentities.keys.toList()
          : (result['selected'] as List).cast<String>();
      final checked = names.toSet();
      if ((!choices.containsKey(nextMode) &&
              (forSubscription || nextMode != 'invalid')) ||
          drafts.containsKey(nextMode) != checked.isNotEmpty ||
          checked.length > limit ||
          checked.length != names.length ||
          rows.any((app) => app.name.isEmpty || app.id.isEmpty)) {
        throw const FormatException();
      }
      rows.sort((a, b) {
        if (checked.contains(a.name) != checked.contains(b.name)) {
          return checked.contains(a.name) ? -1 : 1;
        }
        return a.label.toLowerCase().compareTo(b.label.toLowerCase());
      });
      final inventory = {for (final app in rows) app.name: app};
      if (inventory.length != rows.length ||
          !forSubscription && !checked.every(inventory.containsKey)) {
        throw const FormatException();
      }
      setState(() {
        // Android reports an invalid saved policy as an empty selection.
        // Never use it to erase a draft or to approve a different identity.
        if (mode == null || mode == 'invalid') {
          mode = savedMode = nextMode;
          savedSelection = forSubscription
              ? Map.of(widget.initialIdentities)
              : {for (final name in checked) name: inventory[name]!.id};
          drafts[mode]?.addAll(savedSelection);
        }
        apps = inventory;
        if (filter == _Filter.unavailable && unavailable.isEmpty) {
          filter = _Filter.all;
        }
        needsRefresh = false;
        loading = false;
      });
    } catch (_) {
      if (mounted) {
        setState(() {
          error = mode == null
              ? 'Не удалось получить список приложений.'
              : 'Не удалось обновить список. '
                    'Повторите обновление перед сохранением.';
          needsRefresh = true;
          loading = false;
        });
      }
    }
  }

  bool get canSave =>
      !loading &&
      !needsRefresh &&
      !saving &&
      (mode == 'all' ||
          (drafts.containsKey(mode) &&
              selected.isNotEmpty &&
              selected.length <= limit &&
              unavailable.isEmpty));

  static const exposure =
      'Вне VPN сайты видят обычный IP. DNS и блокировки Velum там не работают. '
      'Блокировка без VPN в Android (Lockdown) может заблокировать прямой трафик.';

  String subscriptionSummary(String choice) => switch (choice) {
    'all' => 'Вернутся правила провайдера и общий выбор приложений Android.',
    'except' => 'Отмеченные приложения пойдут напрямую вне VPN. Для остальных в VPN действуют правила провайдера.',
    'only' => 'Только отмеченные приложения будут в VPN. Для них сохранятся блокировки провайдера. Остальные пойдут вне VPN.',
    _ => throw StateError('Unknown mode'),
  };

  Future<void> save() async {
    if (!canSave) return;
    setState(() {
      saving = true;
      error = null;
    });
    try {
      final apply = widget.onSave;
      if (apply == null) {
        await channel.invokeMethod<void>('save', {
          'mode': mode,
          'identities': selected,
        });
      } else {
        final choice = mode!;
        final identities = Map<String, String>.unmodifiable(selected);
        final accepted = await showDialog<bool>(
          context: context,
          builder: (context) => AlertDialog(
            scrollable: true,
            title: Text('Применить режим «${choices[choice]}»?'),
            content: Text(
              [
                'Только для этой подписки при следующем подключении.',
                if (choice != 'all')
                  'Выбрано приложений: ${identities.length}. Этот выбор заменит общий выбор Android.',
                subscriptionSummary(choice),
                exposure,
              ].join('\n\n'),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(context, false),
                child: const Text('Отмена'),
              ),
              FilledButton(
                onPressed: () => Navigator.pop(context, true),
                child: const Text('Согласен, применить'),
              ),
            ],
          ),
        );
        if (!mounted) return;
        if (accepted != true || ModalRoute.isCurrentOf(context) != true) {
          setState(() => saving = false);
          return;
        }
        if (mode != choice ||
            !mapEquals(identities, selected) ||
            widget.initialMode != savedMode ||
            !mapEquals(widget.initialIdentities, savedSelection)) {
          throw StateError('Selection changed');
        }
        await apply(choice, identities);
      }
      if (mounted && ModalRoute.isCurrentOf(context) == true) {
        Navigator.pop(context, true);
      }
    } catch (e) {
      if (mounted) {
        setState(() {
          saving = false;
          needsRefresh =
              forSubscription || e is PlatformException && e.code == 'invalid';
          error =
              !forSubscription && e is PlatformException && e.code == 'active'
              ? 'Сначала отключите VPN. При постоянном VPN откройте настройки Android.'
              : 'Не удалось сохранить выбор. Обновите список и проверьте приложения.';
        });
      }
    }
  }

  String get selectionLabel => switch (mode) {
    'only' => 'Через VPN: ${selected.length}',
    'except' => 'Вне VPN: ${selected.length}',
    _ => 'Изменения',
  };

  String scopeSummary(String? choice, int count) => switch (choice) {
    'only' || 'except' when count == 0 =>
      'Список пуст. Выберите хотя бы одно приложение.',
    'only' => 'Через VPN: $count. Остальные вне VPN.',
    'except' => 'Вне VPN: $count. Остальные через VPN.',
    'all' when forSubscription => 'Общий выбор Android и правила провайдера.',
    'all' => 'Все приложения через VPN.',
    _ => 'Сохранённый выбор не удалось проверить.',
  };

  Future<void> reviewChanges() async {
    if (saving || loading) return;
    FocusScope.of(context).unfocus();
    // Compare identities, even when a replacement has the same package name.
    final removed = savedSelection.keys.where(
      (name) => mode != savedMode || selected[name] != savedSelection[name],
    );
    final added = selected.keys.where(
      (name) => mode != savedMode || savedSelection[name] != selected[name],
    );
    final restore = await showModalBottomSheet<bool>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      builder: (context) => SafeArea(
        child: ListView(
          shrinkWrap: true,
          padding: const EdgeInsets.all(16),
          children: [
            Text('Изменения', style: Theme.of(context).textTheme.titleLarge),
            const SizedBox(height: 12),
            Text(
              'Сохранено: ${scopeSummary(savedMode, savedSelection.length)}',
            ),
            Text('После сохранения: ${scopeSummary(mode, selected.length)}'),
            if (drafts.entries.any(
              (entry) => entry.key != mode && entry.value.isNotEmpty,
            ))
              const Text('Отметки из других режимов не сохранятся.'),
            if (unavailable.isNotEmpty)
              const Text('Есть изменившиеся или недоступные приложения.'),
            for (final group in [
              ('Сняты отметки', removed),
              ('Поставлены отметки', added),
            ])
              if (group.$2.isNotEmpty) ...[
                const SizedBox(height: 12),
                Text(group.$1, style: Theme.of(context).textTheme.titleMedium),
                for (final name in group.$2)
                  ListTile(
                    contentPadding: EdgeInsets.zero,
                    title: Text(apps[name]?.label ?? 'Недоступно'),
                    subtitle: Text(name),
                  ),
              ],
            if (changed) ...[
              const SizedBox(height: 12),
              const Text('Сброс отменит правки во всех режимах этого экрана.'),
              TextButton(
                onPressed: () => Navigator.pop(context, true),
                child: const Text('Сбросить правки'),
              ),
            ],
            TextButton(
              onPressed: () => Navigator.pop(context, false),
              child: const Text('К выбору'),
            ),
          ],
        ),
      ),
    );
    if (!mounted || restore != true || saving || loading) return;
    setState(() {
      mode = savedMode;
      for (final draft in drafts.values) {
        draft.clear();
      }
      drafts[mode]?.addAll(savedSelection);
      searchField.clear();
      filter = _Filter.all;
      if (!needsRefresh) error = null;
    });
    if (scroll.hasClients) scroll.jumpTo(0);
  }

  Future<void> confirmDiscard() async {
    final discard = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        scrollable: true,
        title: const Text('Выйти без сохранения?'),
        content: const Text('Изменения в выборе приложений будут потеряны.'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('Выйти'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Продолжить выбор'),
          ),
        ],
      ),
    );
    if (mounted && discard == true) Navigator.pop(context);
  }

  void updateFilter({_Filter? show, bool clearSearch = false}) {
    final searching = searchField.text.trim().isNotEmpty;
    setState(() {
      if (clearSearch) searchField.clear();
      if (show != null) filter = show;
    });
    // Measure after the result count changes. With the keyboard open,
    // the pinned search and filter controls can crowd out all rows.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !scroll.hasClients) return;
      final top = settings.currentContext?.size?.height;
      if (top == null || (!searching && scroll.offset <= top)) return;
      final header = searchHeader.currentContext?.size?.height ?? 0;
      final summary = filters.currentContext?.size?.height ?? 0;
      final position = scroll.position;
      final revealResults =
          searchField.text.trim().isNotEmpty &&
          MediaQuery.viewInsetsOf(context).bottom > 0 &&
          position.viewportDimension <
              header + summary + kMinInteractiveDimension;
      final target = revealResults ? top + summary : top;
      scroll.jumpTo(target.clamp(0.0, position.maxScrollExtent));
    });
  }

  Widget modeSettings(BuildContext context) {
    final filtered = drafts.containsKey(mode);
    final hasOtherSelection =
        (savedMode != mode && savedSelection.isNotEmpty) ||
        drafts.entries.any(
          (entry) => entry.key != mode && entry.value.isNotEmpty,
        );
    return Padding(
      key: settings,
      padding: const EdgeInsets.fromLTRB(16, 16, 16, 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (mode == 'invalid')
            const Text(
              'Не удалось проверить сохранённый выбор. Возможно, приложение изменилось или удалено. Обновите список или укажите приложения заново.',
            ),
          DropdownButtonFormField<String>(
            key: ValueKey(mode),
            isExpanded: true,
            isDense: false,
            itemHeight: null,
            initialValue: choices.containsKey(mode) ? mode : null,
            decoration: InputDecoration(
              labelText: forSubscription
                  ? 'Режим подписки'
                  : 'Кто использует VPN',
            ),
            items: [
              for (final item in choices.entries)
                DropdownMenuItem(value: item.key, child: Text(item.value)),
            ],
            onChanged: saving
                ? null
                : (value) => setState(() {
                    if (mode != value) {
                      searchField.clear();
                      filter = _Filter.all;
                    }
                    mode = value;
                    if (!needsRefresh) error = null;
                  }),
          ),
          const SizedBox(height: 12),
          if (forSubscription) ...[
            Text(subscriptionSummary(mode!)),
            if (filtered) ...[
              const SizedBox(height: 8),
              Text(
                'За пределами VPN виден ваш обычный IP. '
                'Lockdown может заблокировать этот трафик.',
                style: Theme.of(context).textTheme.bodySmall,
              ),
            ],
          ] else if (!filtered)
            const Text(
              'Действует на этом устройстве при следующем подключении.',
            ),
          if (!forSubscription && filtered) ...[
            Text(
              mode == 'only'
                  ? 'VPN используют только отмеченные приложения.'
                  : 'Отмеченные приложения работают вне VPN.',
            ),
            const SizedBox(height: 8),
            const Text(
              'Вне VPN трафик может идти напрямую, без правил и DNS Velum. '
              'Если в Android включена блокировка без VPN (Lockdown), приложения вне VPN могут остаться без сети.',
            ),
            const SizedBox(height: 8),
            Text(
              'Доступны приложения с ярлыком и отдельным UID.',
              style: Theme.of(context).textTheme.bodySmall,
            ),
          ],
          if (savedMode == 'invalid' && mode != 'invalid') ...[
            const SizedBox(height: 8),
            const Text('При сохранении вы замените прежний выбор приложений.'),
          ] else if (hasOtherSelection) ...[
            const SizedBox(height: 8),
            Text(
              filtered
                  ? 'Сохранится только список для этого режима.'
                  : 'При сохранении списки выбранных приложений будут очищены.',
              style: Theme.of(context).textTheme.bodyMedium
                  ?.copyWith(fontWeight: FontWeight.bold),
            ),
          ],
        ],
      ),
    );
  }

  Widget appSearch(BuildContext context) => ColoredBox(
    key: searchHeader,
    color: Theme.of(context).scaffoldBackgroundColor,
    child: Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
      child: TextField(
        key: ValueKey(mode),
        enabled: !saving,
        controller: searchField,
        textInputAction: TextInputAction.search,
        autocorrect: false,
        enableSuggestions: false,
        decoration: InputDecoration(
          prefixIcon: const Icon(Icons.search),
          labelText: 'Имя или пакет',
          suffixIcon: searchField.text.isEmpty
              ? null
              : IconButton(
                  tooltip: 'Очистить поиск',
                  icon: const Icon(Icons.close),
                  onPressed: () => updateFilter(clearSearch: true),
                ),
        ),
        onChanged: (_) => updateFilter(),
      ),
    ),
  );

  bool get canEditGroup =>
      !saving &&
      !loading &&
      !needsRefresh &&
      drafts.containsKey(mode) &&
      unavailable.isEmpty;

  Future<void> editGroup(List<_App> matches, {required bool check}) async {
    if (!canEditGroup || ModalRoute.of(context)?.isCurrent != true) return;
    final originalMode = mode!;
    final filter = (searchField.text, onlySelected);
    final original = {...selected};
    final next = {...original};
    for (final app in matches) {
      if (apps[app.name]?.id != app.id) return;
      if (check) {
        next[app.name] = app.id;
      } else {
        next.remove(app.name);
      }
    }
    final count = (next.length - original.length).abs();
    if (count == 0 || next.length > limit) return;
    final outside = check == (originalMode == 'except');
    final title = outside
        ? 'Вне VPN?'
        : check
        ? 'Выбрать найденные?'
        : 'Снять отметки?';
    final route = outside
        ? 'Эти приложения окажутся вне VPN. Трафик может идти напрямую, без правил и DNS Velum.'
        : 'Эти приложения будут использовать VPN.';
    final note = next.isEmpty
        ? 'Перед сохранением выберите хотя бы одно приложение.'
        : 'Чтобы применить выбор при следующем подключении, нажмите «Сохранить».';
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        scrollable: true,
        title: Text(title),
        content: Text(
          'Изменений по фильтру — $count. Режим «${choices[originalMode]}».\n'
          '$route\n\n$note',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Отмена'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: Text(check ? 'Выбрать' : 'Снять'),
          ),
        ],
      ),
    );
    // A replacement must never inherit approval for an earlier UID or signer.
    if (!mounted ||
        confirmed != true ||
        !canEditGroup ||
        mode != originalMode ||
        filter != (searchField.text, onlySelected) ||
        !mapEquals(original, selected) ||
        matches.any((app) => apps[app.name]?.id != app.id)) {
      return;
    }
    setState(() => drafts[originalMode] = next);
  }

  Widget groupActions(List<_App> matches, int hidden, bool compact) {
    final checked = selected.length - hidden;
    final overLimit = matches.length + hidden > limit;
    final enabled = canEditGroup;
    final add = enabled && checked < matches.length && !overLimit
        ? () => editGroup(matches, check: true)
        : null;
    final remove = enabled && checked > 0
        ? () => editGroup(matches, check: false)
        : null;
    final found = Text('Найдено ${matches.length}');
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (compact)
          Row(
            children: [
              Expanded(child: found),
              IconButton(
                tooltip: 'Выбрать все найденные',
                onPressed: add,
                icon: const Icon(Icons.select_all),
              ),
              IconButton(
                tooltip: 'Снять отметки у найденных',
                onPressed: remove,
                icon: const Icon(Icons.deselect),
              ),
            ],
          )
        else
          Wrap(
            alignment: WrapAlignment.spaceBetween,
            crossAxisAlignment: WrapCrossAlignment.center,
            spacing: 8,
            children: [
              found,
              TextButton(onPressed: add, child: const Text('Выбрать все')),
              TextButton(onPressed: remove, child: const Text('Снять отметки')),
            ],
          ),
        if (overLimit && selected.length < limit)
          Text(
            'Чтобы выбрать все найденные, уточните поиск. Лимит — $limit приложений.',
          ),
      ],
    );
  }

  Widget appFilters(int hidden, List<_App> matches, int staleMatches) {
    final hasStale = unavailable.isNotEmpty;
    final found = matches.length + staleMatches;
    final compact =
        MediaQuery.sizeOf(context).width <
        MediaQuery.textScalerOf(context).scale(14) * 16;
    final enabled = !saving && (selected.isNotEmpty || onlySelected);
    final count = 'Выбрано ${selected.length} из $limit';
    final hiddenCount = 'Скрыто выбранных приложений — $hidden';
    void toggle() => updateFilter(
      show: onlySelected ? _Filter.all : _Filter.selected,
      clearSearch: true,
    );
    return Padding(
      key: found > 0 ? filters : null,
      padding: const EdgeInsets.symmetric(horizontal: 16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (compact)
            Row(
              children: [
                Expanded(
                  child: Semantics(
                    liveRegion: true,
                    child: Text(
                      'Выбрано ${selected.length}/$limit${hidden > 0 ? '\nСкрыто $hidden' : ''}',
                      semanticsLabel: hidden > 0
                          ? '$count. $hiddenCount'
                          : count,
                    ),
                  ),
                ),
                IconButton(
                  tooltip: onlySelected
                      ? 'Показать все приложения'
                      : 'Показать выбранные',
                  isSelected: onlySelected,
                  icon: const Icon(Icons.filter_list),
                  selectedIcon: const Icon(Icons.filter_list_off),
                  onPressed: enabled ? toggle : null,
                ),
              ],
            )
          else ...[
            Wrap(
              alignment: WrapAlignment.spaceBetween,
              crossAxisAlignment: WrapCrossAlignment.center,
              spacing: 8,
              children: [
                Text(count),
                FilterChip(
                  label: const Text(
                    'Показать выбранные',
                    softWrap: true,
                    maxLines: 3,
                  ),
                  selected: onlySelected,
                  onSelected: enabled ? (_) => toggle() : null,
                ),
              ],
            ),
            if (hidden > 0)
              Semantics(liveRegion: true, child: Text(hiddenCount)),
          ],
          if (hasStale)
            Align(
              alignment: Alignment.centerLeft,
              child: FilterChip(
                label: Text(
                  'Изменились или недоступны (${unavailable.length})',
                ),
                selected: filter == _Filter.unavailable,
                onSelected: saving
                    ? null
                    : (value) => updateFilter(
                        show: value ? _Filter.unavailable : _Filter.all,
                        clearSearch: true,
                      ),
              ),
            ),
          if (hasStale || found == 0)
            Semantics(liveRegion: true, child: Text('Найдено $found'))
          else
            groupActions(matches, hidden, compact),
          if (selected.length >= limit)
            const Text(
              'Чтобы выбрать другое приложение, сначала снимите одну отметку.',
            ),
          const Divider(),
          if (found == 0) ...[
            Text(
              apps.isEmpty && !hasStale
                  ? 'Нет доступных приложений'
                  : onlySelected && selected.isEmpty
                  ? 'Нет выбранных приложений'
                  : 'Нет подходящих приложений',
            ),
            if (apps.isNotEmpty || hasStale)
              TextButton(
                onPressed: saving
                    ? null
                    : () => updateFilter(show: _Filter.all, clearSearch: true),
                child: const Text('Сбросить фильтры'),
              ),
          ],
        ],
      ),
    );
  }

  Widget appTile(BuildContext context, _App app) {
    final checked = selected.containsKey(app.name);
    return CheckboxListTile(
      key: ValueKey(app.name),
      contentPadding: const EdgeInsets.symmetric(horizontal: 16),
      title: Text(app.label),
      subtitle: Text(app.name, style: Theme.of(context).textTheme.bodySmall),
      selected: checked,
      value: checked,
      onChanged: saving || selected.length >= limit && !checked
          ? null
          : (value) => setState(() {
              if (value == true) {
                if (selected.length < limit) selected[app.name] = app.id;
              } else {
                selected.remove(app.name);
              }
            }),
    );
  }

  Widget appList(BuildContext context) {
    final filtered = drafts.containsKey(mode);
    final search = searchField.text.trim().toLowerCase();
    final visible = <_App>[];
    final stale = unavailable.toSet();
    final staleMatches = stale
        .where(
          (name) =>
              name.toLowerCase().contains(search) ||
              (apps[name]?.label.toLowerCase().contains(search) ?? false),
        )
        .toList();
    var hidden = selected.length - staleMatches.length;
    if (filtered && filter != _Filter.unavailable) {
      for (final app in apps.values) {
        if (stale.contains(app.name)) continue;
        final checked = selected.containsKey(app.name);
        if (onlySelected && !checked) continue;
        if (search.isEmpty ||
            app.label.toLowerCase().contains(search) ||
            app.name.toLowerCase().contains(search)) {
          visible.add(app);
          if (checked) hidden--;
        }
      }
    }
    return CustomScrollView(
      controller: scroll,
      keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
      slivers: [
        if (mode != null)
          SliverToBoxAdapter(child: modeSettings(context))
        else
          SliverToBoxAdapter(
            child: Column(
              children: [
                Text(
                  error!,
                  style: TextStyle(color: Theme.of(context).colorScheme.error),
                ),
                TextButton(onPressed: load, child: const Text('Повторить')),
              ],
            ),
          ),
        if (filtered) ...[
          PinnedHeaderSliver(child: appSearch(context)),
          SliverToBoxAdapter(
            child: appFilters(hidden, visible, staleMatches.length),
          ),
          if (staleMatches.isNotEmpty)
            SliverList.list(
              children: [
                for (final name in staleMatches)
                  ListTile(
                    title: const Text('Приложение изменилось или недоступно'),
                    subtitle: Text(name),
                    trailing: IconButton(
                      tooltip: 'Снять отметку',
                      icon: const Icon(Icons.close),
                      onPressed: saving
                          ? null
                          : () => setState(() {
                              selected.remove(name);
                              if (filter == _Filter.unavailable &&
                                  unavailable.isEmpty) {
                                filter = _Filter.all;
                              }
                            }),
                    ),
                  ),
              ],
            ),
          SliverList.builder(
            itemCount: visible.length,
            itemBuilder: (context, index) => appTile(context, visible[index]),
          ),
          const SliverToBoxAdapter(child: SizedBox(height: 16)),
        ],
      ],
    );
  }

  Widget quickFilter() {
    final target = unavailable.isNotEmpty
        ? _Filter.unavailable
        : _Filter.selected;
    final reset = filter != _Filter.all;
    return IconButton(
      style: IconButton.styleFrom(minimumSize: const Size.square(48)),
      tooltip: reset
          ? 'Сбросить фильтры'
          : target == _Filter.unavailable
          ? 'Только изменившиеся и недоступные приложения'
          : 'Перейти к выбранным приложениям',
      icon: Icon(reset ? Icons.filter_alt_off : Icons.filter_alt),
      onPressed: saving || loading
          ? null
          : () => updateFilter(
              show: reset ? _Filter.all : target,
              clearSearch: true,
            ),
    );
  }

  Widget saveActions(BuildContext context) => Row(
    children: [
      if (MediaQuery.viewInsetsOf(context).bottom > 0 ||
          MediaQuery.sizeOf(context).width <
              MediaQuery.textScalerOf(context).scale(14) * 16)
        IconButton(
          tooltip: 'Проверить изменения. $selectionLabel',
          icon: const Icon(Icons.fact_check_outlined),
          onPressed: saving || loading ? null : reviewChanges,
        )
      else
        Expanded(
          child: Tooltip(
            message: 'Проверить изменения',
            child: TextButton.icon(
              style: TextButton.styleFrom(
                minimumSize: const Size.fromHeight(48),
                padding: const EdgeInsets.symmetric(horizontal: 4),
              ),
              icon: const Icon(Icons.fact_check_outlined),
              label: Text(selectionLabel),
              onPressed: saving || loading ? null : reviewChanges,
            ),
          ),
        ),
      const SizedBox(width: 8),
      Expanded(
        child: FilledButton(
          style: FilledButton.styleFrom(
            minimumSize: const Size.fromHeight(48),
            padding: const EdgeInsets.symmetric(horizontal: 4),
          ),
          onPressed: canSave ? save : null,
          child: Text(saving ? 'Сохранение…' : 'Сохранить'),
        ),
      ),
    ],
  );

  @override
  Widget build(BuildContext context) {
    final warning =
        error ??
        (unavailable.isNotEmpty
            ? 'Снимите отметки с изменившихся или недоступных приложений.'
            : null);
    return PopScope(
      canPop: !saving && !changed,
      onPopInvokedWithResult: (popped, _) {
        if (!popped && !saving && changed) confirmDiscard();
      },
      child: Scaffold(
        appBar: AppBar(
          title: Text(
            forSubscription ? 'Приложения подписки' : 'Приложения VPN',
            style: Theme.of(context).textTheme.titleMedium,
          ),
          actions: [
            if (selected.isNotEmpty || onlySelected) quickFilter(),
            if (mode != null)
              IconButton(
                tooltip: 'Обновить список',
                icon: const Icon(Icons.refresh),
                onPressed: loading || saving ? null : load,
              ),
          ],
        ),
        body: SafeArea(
          child: Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 680),
              child: loading
                  ? const Center(child: CircularProgressIndicator())
                  : appList(context),
            ),
          ),
        ),
        bottomNavigationBar: mode == null
            ? null
            : SafeArea(
                minimum: const EdgeInsets.symmetric(
                  horizontal: 16,
                  vertical: 8,
                ),
                child: Center(
                  heightFactor: 1,
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 648),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        if (warning != null)
                          ConstrainedBox(
                            constraints: BoxConstraints(
                              maxHeight:
                                  MediaQuery.sizeOf(context).height * .22,
                            ),
                            child: SingleChildScrollView(
                              child: Text(
                                warning,
                                style: TextStyle(
                                  color: Theme.of(context).colorScheme.error,
                                ),
                              ),
                            ),
                          ),
                        saveActions(context),
                      ],
                    ),
                  ),
                ),
              ),
      ),
    );
  }
}
