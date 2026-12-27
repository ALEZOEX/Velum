import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'arena_icons.dart';
import 'arena_style.dart';
import 'client.dart';

Future<void> showArenaLogs(BuildContext context, VelumClient client) =>
    showDialog<void>(
      context: context,
      barrierColor: Colors.black.withValues(alpha: .75),
      builder: (_) => ArenaLogs(client: client),
    );

class ArenaLogs extends StatefulWidget {
  const ArenaLogs({super.key, required this.client});
  final VelumClient client;
  @override
  State<ArenaLogs> createState() => _ArenaLogsState();
}

class _ArenaLogsState extends State<ArenaLogs> {
  ColorScheme get colors => Theme.of(context).colorScheme;
  final search = TextEditingController();
  final searchFocus = FocusNode();
  final scroll = ScrollController();
  bool errors = false;
  bool warnings = false;
  bool config = false;
  String get settings =>
      const JsonEncoder.withIndent('  ').convert(widget.client.settings);

  // The daemon can relay sing-box WARN and Xray [Warning] lines as info.
  static final _warningPrefix = RegExp(
    r'^[\d\s+:/.,-]*(?:\[warning\]|warn(?:ing)?\b)',
    caseSensitive: false,
  );

  @override
  void dispose() {
    search.dispose();
    searchFocus.dispose();
    scroll.dispose();
    super.dispose();
  }

  void _focusSearch() {
    searchFocus.requestFocus();
    search.selection = TextSelection(
      baseOffset: 0,
      extentOffset: search.text.length,
    );
  }

  void _filter(VoidCallback change) {
    setState(change);
    if (scroll.hasClients) scroll.jumpTo(0);
  }

  void _reset() => _filter(() {
    search.clear();
    errors = warnings = false;
  });

  List<String> _filteredLines() {
    final query = search.text.trim().toLowerCase();
    final lines = <String>[];
    for (final row in widget.client.logs) {
      final level = '${row['level'] ?? 'INFO'}';
      final message = '${row['message'] ?? ''}';
      if (errors || warnings) {
        final matches = switch (level.toLowerCase()) {
          'error' || 'fatal' => errors,
          'warning' || 'warn' => warnings,
          'info' => warnings && _warningPrefix.hasMatch(message),
          _ => false,
        };
        if (!matches) continue;
      }
      final line = '${row['time'] ?? ''} [$level] $message';
      if (query.isEmpty || line.toLowerCase().contains(query)) lines.add(line);
    }
    return lines;
  }

  Widget _filters(int count) => Wrap(
    spacing: 8,
    crossAxisAlignment: WrapCrossAlignment.center,
    children: [
      SizedBox(
        width: 280,
        child: TextField(
          controller: search,
          focusNode: searchFocus,
          autocorrect: false,
          enableSuggestions: false,
          enableIMEPersonalizedLearning: false,
          textInputAction: TextInputAction.search,
          onChanged: (_) => _filter(() {}),
          style: const TextStyle(fontSize: 12),
          decoration: const InputDecoration(
            hintText: 'Поиск в журнале (Ctrl+F)',
            prefixIcon: ArenaGlyph('Search'),
            isDense: true,
            contentPadding: EdgeInsets.symmetric(vertical: 10, horizontal: 12),
          ),
        ),
      ),
      FilterChip(
        label: const Text('Ошибки'),
        selected: errors,
        onSelected: (value) => _filter(() => errors = value),
      ),
      FilterChip(
        label: const Text('Предупреждения'),
        selected: warnings,
        onSelected: (value) => _filter(() => warnings = value),
      ),
      Text(
        '$count из ${widget.client.logs.length}',
        style: const TextStyle(fontSize: 12),
      ),
      IconButton(
        tooltip: 'Сбросить поиск и фильтры',
        onPressed: search.text.isNotEmpty || errors || warnings ? _reset : null,
        icon: const ArenaGlyph('RotateCcw'),
      ),
    ],
  );

  // Keep the output visible when controls wrap in short desktop windows.
  Widget _controls(int count, double maxHeight) => ConstrainedBox(
    constraints: BoxConstraints(maxHeight: maxHeight),
    child: SingleChildScrollView(
      primary: false,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Wrap(
            alignment: WrapAlignment.spaceBetween,
            spacing: 12,
            runSpacing: 8,
            children: [
              Wrap(
                children: [
                  TextButton(
                    onPressed: () => setState(() => config = false),
                    style: TextButton.styleFrom(
                      backgroundColor: !config
                          ? colors.selectedTab
                          : Colors.transparent,
                    ),
                    child: const Text(
                      'Журнал sing-box',
                      style: TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.bold,
                      ),
                    ),
                  ),
                  TextButton(
                    onPressed: () => setState(() => config = true),
                    style: TextButton.styleFrom(
                      backgroundColor: config
                          ? colors.selectedTab
                          : Colors.transparent,
                    ),
                    child: const Text(
                      'settings.json',
                      style: TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.bold,
                      ),
                    ),
                  ),
                ],
              ),
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  TextButton.icon(
                    onPressed: () => config
                        ? Clipboard.setData(ClipboardData(text: settings))
                        : widget.client.clearLocalLogs(),
                    icon: ArenaGlyph(config ? 'Copy' : 'Trash2', size: 14),
                    label: Text(
                      config ? 'Копировать' : 'Очистить',
                      style: const TextStyle(fontSize: 12),
                    ),
                  ),
                  IconButton(
                    tooltip: 'Закрыть журнал',
                    onPressed: () => Navigator.pop(context),
                    icon: const ArenaGlyph('X'),
                  ),
                ],
              ),
            ],
          ),
          const Divider(),
          const SizedBox(height: 12),
          if (!config) ...[_filters(count), const SizedBox(height: 8)],
        ],
      ),
    ),
  );

  @override
  Widget build(BuildContext context) => CallbackShortcuts(
    bindings: {
      if (!config)
        const SingleActivator(LogicalKeyboardKey.keyF, control: true):
            _focusSearch,
    },
    child: Focus(
      autofocus: true,
      skipTraversal: true,
      child: AnimatedBuilder(animation: widget.client, builder: _dialog),
    ),
  );

  Widget _dialog(BuildContext context, Widget? _) {
    final lines = config ? const <String>[] : _filteredLines();
    return Dialog(
      backgroundColor: colors.dialogSurface,
      insetPadding: const EdgeInsets.all(16),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(24),
        side: const BorderSide(color: Color(0x38a855f7)),
      ),
      child: ConstrainedBox(
        constraints: BoxConstraints(
          maxWidth: 768,
          maxHeight: MediaQuery.sizeOf(context).height * .86,
        ),
        child: Padding(
          padding: const EdgeInsets.all(20),
          child: LayoutBuilder(
            builder: (context, bounds) => Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                _controls(lines.length, bounds.maxHeight * .65),
                Flexible(
                  child: Container(
                    constraints: const BoxConstraints(minHeight: 320),
                    width: double.infinity,
                    padding: const EdgeInsets.all(14),
                    decoration: BoxDecoration(
                      color: colors.isDark
                          ? const Color(0x8c000000)
                          : colors.surfaceContainerLowest,
                      borderRadius: BorderRadius.circular(16),
                      border: Border.all(
                        color: Colors.white.withValues(alpha: .1),
                      ),
                    ),
                    child: SingleChildScrollView(
                      controller: scroll,
                      child: SelectableText(
                        config
                            ? settings
                            : widget.client.logs.isEmpty
                            ? 'Журнал пуст — включите соединение или проверку пинга'
                            : lines.isEmpty
                            ? 'Нет подходящих записей'
                            : lines.join('\n'),
                        style: TextStyle(
                          fontFamily: 'ArenaMono',
                          fontSize: 12,
                          color: config
                              ? colors.isDark
                                    ? const Color(0xffd9f99d)
                                    : colors.primary
                              : colors.isDark
                              ? const Color(0xffe9d5ff)
                              : colors.onSurface,
                        ),
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
