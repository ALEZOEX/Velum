import 'package:flutter/foundation.dart' show setEquals;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

/// Local OS policy. Neither the package inventory nor the selection is sent
/// to the network engine or included in a portable routing profile.
class MobileAppScope extends StatefulWidget {
  const MobileAppScope({super.key});

  @override
  State<MobileAppScope> createState() => _MobileAppScopeState();
}

typedef _App = ({String name, String label, String id});

class _MobileAppScopeState extends State<MobileAppScope> {
  static const channel = MethodChannel('app.velum/apps');
  static const choices = {
    'all': 'Все приложения',
    'only': 'Только выбранные',
    'except': 'Все, кроме выбранных',
  };
  static const limit = 128;

  // Changing the mode must neither erase work nor invert the same packages.
  // Only the active mode's selection is ever written to Android.
  final drafts = {'only': <String>{}, 'except': <String>{}};
  String? savedMode;
  Set<String> savedSelection = const {};
  Set<String> get selected => drafts[mode] ?? const <String>{};
  bool get changed =>
      mode != savedMode ||
      drafts.entries.any(
        (entry) => !setEquals(
          entry.value,
          entry.key == savedMode ? savedSelection : const <String>{},
        ),
      );

  final scroll = ScrollController();
  final settings = GlobalKey();
  List<_App> apps = [];
  String? mode;
  final searchField = TextEditingController();
  bool onlySelected = false;
  String? error;
  bool loading = true;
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
      final checked = (result['selected'] as List).cast<String>().toSet();
      rows.sort((a, b) {
        if (checked.contains(a.name) != checked.contains(b.name)) {
          return checked.contains(a.name) ? -1 : 1;
        }
        return a.label.toLowerCase().compareTo(b.label.toLowerCase());
      });
      setState(() {
        mode = result['mode'] as String;
        savedMode = mode;
        savedSelection = checked;
        drafts[mode]?.addAll(checked);
        apps = rows;
        loading = false;
      });
    } catch (_) {
      if (mounted) {
        setState(() {
          error = 'Не удалось получить список приложений.';
          loading = false;
        });
      }
    }
  }

  bool get canSave =>
      !saving &&
      (mode == 'all' ||
          (drafts.containsKey(mode) &&
              selected.isNotEmpty &&
              selected.length <= limit));

  Future<void> save() async {
    if (!canSave) return;
    setState(() {
      saving = true;
      error = null;
    });
    try {
      await channel.invokeMethod<void>('save', {
        'mode': mode,
        'identities': {
          if (mode != 'all')
            for (final app in apps.where((a) => selected.contains(a.name)))
              app.name: app.id,
        },
      });
      if (mounted) Navigator.pop(context, true);
    } catch (e) {
      if (mounted) {
        setState(() {
          saving = false;
          error = e is PlatformException && e.code == 'active'
              ? 'Сначала отключите VPN. При постоянном VPN откройте настройки Android.'
              : 'Не удалось сохранить выбор. Откройте список заново и проверьте приложения.';
        });
      }
    }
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

  void updateFilter({bool? onlyChecked, bool clearSearch = false}) {
    // When searching deep in the list, show matches from the first row.
    final top = settings.currentContext?.size?.height;
    if (top != null && scroll.hasClients && scroll.offset > top) {
      scroll.jumpTo(top);
    }
    setState(() {
      if (clearSearch) searchField.clear();
      if (onlyChecked != null) onlySelected = onlyChecked;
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
              'Выбранное приложение изменилось или удалено. Укажите приложения заново.',
            ),
          DropdownButtonFormField<String>(
            isExpanded: true,
            isDense: false,
            itemHeight: null,
            initialValue: choices.containsKey(mode) ? mode : null,
            decoration: const InputDecoration(labelText: 'Кто использует VPN'),
            items: [
              for (final item in choices.entries)
                DropdownMenuItem(value: item.key, child: Text(item.value)),
            ],
            onChanged: saving
                ? null
                : (value) => setState(() {
                    if (mode != value) {
                      searchField.clear();
                      onlySelected = false;
                    }
                    mode = value;
                    error = null;
                  }),
          ),
          const SizedBox(height: 12),
          if (!filtered)
            const Text(
              'Действует на этом устройстве при следующем подключении.',
            ),
          if (filtered) ...[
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
          if (hasOtherSelection) ...[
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

  Widget appFilters(int hidden, bool empty) {
    final compact =
        MediaQuery.sizeOf(context).width <
        MediaQuery.textScalerOf(context).scale(14) * 16;
    final enabled = !saving && (selected.isNotEmpty || onlySelected);
    final count = 'Выбрано ${selected.length} из $limit';
    final hiddenCount = 'Скрыто выбранных приложений — $hidden';
    void toggle() =>
        updateFilter(onlyChecked: !onlySelected, clearSearch: true);
    return Padding(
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
          if (selected.length >= limit)
            const Text(
              'Чтобы выбрать другое приложение, сначала снимите одну отметку.',
            ),
          const Divider(),
          if (empty) ...[
            Text(
              apps.isEmpty
                  ? 'Нет доступных приложений'
                  : onlySelected && selected.isEmpty
                  ? 'Нет выбранных приложений'
                  : 'Нет подходящих приложений',
            ),
            if (apps.isNotEmpty)
              TextButton(
                onPressed: saving
                    ? null
                    : () => updateFilter(onlyChecked: false, clearSearch: true),
                child: const Text('Сбросить фильтры'),
              ),
          ],
        ],
      ),
    );
  }

  Widget appTile(BuildContext context, _App app) {
    final checked = selected.contains(app.name);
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
                if (selected.length < limit) selected.add(app.name);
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
    var hidden = 0;
    if (filtered) {
      for (final app in apps) {
        final checked = selected.contains(app.name);
        if (onlySelected && !checked) continue;
        if (search.isEmpty ||
            app.label.toLowerCase().contains(search) ||
            app.name.toLowerCase().contains(search)) {
          visible.add(app);
        } else if (checked) {
          hidden++;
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
                TextButton(
                  onPressed: () {
                    setState(() {
                      error = null;
                      loading = true;
                    });
                    load();
                  },
                  child: const Text('Повторить'),
                ),
              ],
            ),
          ),
        if (filtered) ...[
          PinnedHeaderSliver(child: appSearch(context)),
          SliverToBoxAdapter(child: appFilters(hidden, visible.isEmpty)),
          SliverList.builder(
            itemCount: visible.length,
            itemBuilder: (context, index) => appTile(context, visible[index]),
          ),
          const SliverToBoxAdapter(child: SizedBox(height: 16)),
        ],
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    return PopScope(
      canPop: !saving && !changed,
      onPopInvokedWithResult: (popped, _) {
        if (!popped && !saving && changed) confirmDiscard();
      },
      child: Scaffold(
        appBar: AppBar(
          title: Text(
            'Приложения VPN',
            style: Theme.of(context).textTheme.titleMedium,
          ),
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
                        if (error != null)
                          ConstrainedBox(
                            constraints: BoxConstraints(
                              maxHeight:
                                  MediaQuery.sizeOf(context).height * .22,
                            ),
                            child: SingleChildScrollView(
                              child: Text(
                                error!,
                                style: TextStyle(
                                  color: Theme.of(context).colorScheme.error,
                                ),
                              ),
                            ),
                          ),
                        FilledButton(
                          style: FilledButton.styleFrom(
                            minimumSize: const Size.fromHeight(48),
                          ),
                          onPressed: canSave ? save : null,
                          child: Text(saving ? 'Сохранение…' : 'Сохранить'),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
      ),
    );
  }
}
