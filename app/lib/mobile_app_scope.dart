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
  final selected = <String>{};
  List<_App> apps = [];
  String? mode;
  final searchField = TextEditingController();
  String search = '';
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
        selected.addAll(checked);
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

  Future<void> save() async {
    if (saving || !choices.containsKey(mode)) return;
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

  @override
  Widget build(BuildContext context) {
    final visible = apps
        .where(
          (a) =>
              (!onlySelected || selected.contains(a.name)) &&
              (a.label.toLowerCase().contains(search) ||
                  a.name.toLowerCase().contains(search)),
        )
        .toList();
    final filtered = mode == 'only' || mode == 'except';
    final canSave =
        !saving &&
        (mode == 'all' ||
            (filtered && selected.isNotEmpty && selected.length <= 128));
    return PopScope(
      canPop: !saving,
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
                  : ListView(
                      keyboardDismissBehavior:
                          ScrollViewKeyboardDismissBehavior.onDrag,
                      padding: const EdgeInsets.all(16),
                      children: [
                        if (mode != null) ...[
                          if (mode == 'invalid')
                            const Text(
                              'Выбранное приложение изменилось или удалено. Укажите приложения заново.',
                            ),
                          DropdownButtonFormField<String>(
                            isExpanded: true,
                            isDense: false,
                            itemHeight: null,
                            initialValue: choices.containsKey(mode)
                                ? mode
                                : null,
                            decoration: const InputDecoration(
                              labelText: 'Кто использует VPN',
                            ),
                            items: [
                              for (final item in choices.entries)
                                DropdownMenuItem(
                                  value: item.key,
                                  child: Text(item.value),
                                ),
                            ],
                            onChanged: saving
                                ? null
                                : (value) => setState(() {
                                    if (mode != value) {
                                      selected.clear();
                                      searchField.clear();
                                      onlySelected = false;
                                      search = '';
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
                                  ? 'Только отмеченные приложения попадут в VPN. Все остальные смогут выходить в сеть напрямую.'
                                  : 'Отмеченные приложения смогут выходить в сеть напрямую, в обход правил Velum.',
                            ),
                            const SizedBox(height: 8),
                            Text(
                              'Android может блокировать доступ вне VPN. Доступны приложения с ярлыком и отдельным UID.',
                              style: Theme.of(context).textTheme.bodySmall,
                            ),
                            const SizedBox(height: 12),
                            TextField(
                              key: ValueKey(mode),
                              enabled: !saving,
                              controller: searchField,
                              textInputAction: TextInputAction.search,
                              decoration: InputDecoration(
                                prefixIcon: const Icon(Icons.search),
                                labelText: 'Имя или пакет',
                                suffixIcon: searchField.text.isEmpty
                                    ? null
                                    : IconButton(
                                        tooltip: 'Очистить поиск',
                                        icon: const Icon(Icons.close),
                                        onPressed: () => setState(() {
                                          searchField.clear();
                                          search = '';
                                        }),
                                      ),
                              ),
                              onChanged: (value) => setState(
                                () => search = value.trim().toLowerCase(),
                              ),
                            ),
                            const SizedBox(height: 8),
                            Wrap(
                              alignment: WrapAlignment.spaceBetween,
                              crossAxisAlignment: WrapCrossAlignment.center,
                              spacing: 8,
                              children: [
                                Text('Выбрано ${selected.length} из 128'),
                                FilterChip(
                                  label: const Text('Показать выбранные'),
                                  selected: onlySelected,
                                  onSelected:
                                      saving ||
                                          selected.isEmpty && !onlySelected
                                      ? null
                                      : (value) => setState(
                                          () => onlySelected = value,
                                        ),
                                ),
                              ],
                            ),
                            const Divider(),
                          ],
                        ],
                        if (error != null && mode == null)
                          Text(
                            error!,
                            style: TextStyle(
                              color: Theme.of(context).colorScheme.error,
                            ),
                          ),
                        if (mode == null)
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
                        if (filtered && visible.isEmpty)
                          const Padding(
                            padding: EdgeInsets.all(16),
                            child: Text('Нет подходящих приложений'),
                          ),
                        if (filtered)
                          for (final app in visible)
                            CheckboxListTile(
                              key: ValueKey(app.name),
                              contentPadding: EdgeInsets.zero,
                              title: Text(app.label),
                              subtitle: Text(
                                app.name,
                                style: Theme.of(context).textTheme.bodySmall,
                              ),
                              selected: selected.contains(app.name),
                              value: selected.contains(app.name),
                              onChanged:
                                  saving ||
                                      (selected.length >= 128 &&
                                          !selected.contains(app.name))
                                  ? null
                                  : (value) => setState(() {
                                      if (value == true) {
                                        selected.add(app.name);
                                      } else {
                                        selected.remove(app.name);
                                      }
                                    }),
                            ),
                      ],
                    ),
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
