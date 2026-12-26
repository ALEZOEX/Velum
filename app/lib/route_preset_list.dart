import 'package:flutter/material.dart';

import 'route_preset.dart';
import 'route_rules.dart';

String routeListSummary(List<RouteRule> rules) {
  final action = rules.first['action']!;
  final domains = rules.where((rule) => rule['type'] == 'domain').length;
  return [
    '${routeActions[action]} · правил ${rules.length}. '
        'Доменов с поддоменами — $domains, сетей — ${rules.length - domains}.',
    if (action == 'direct') 'Соединения в обход VPN могут раскрыть ваш IP.',
    if (hasBroadDirect(rules))
      'Сеть с префиксом /0 охватывает все адреса этой версии IP.',
    if (domains > 0)
      switch (action) {
        'direct' => 'DNS для этих доменов тоже пойдёт напрямую.',
        'block' => 'DNS для этих доменов тоже блокируется.',
        _ => 'DNS для этих доменов пойдёт через прокси.',
      },
    'Для остальных адресов действуют общие прямые исключения, затем прокси.',
  ].join(' ');
}

Future<List<RouteRule>?> editRouteList(BuildContext context) {
  var action = 'proxy';
  var input = '';
  List<RouteRule>? rules;
  var duplicates = 0;
  String? error;

  void validate() {
    try {
      final result = parseRouteList(input, action);
      rules = result.rules;
      duplicates = result.duplicates;
      error = null;
    } on FormatException catch (e) {
      rules = null;
      duplicates = 0;
      error = e.message;
    }
  }

  return showDialog<List<RouteRule>>(
    context: context,
    builder: (context) => StatefulBuilder(
      builder: (context, refresh) {
        final theme = Theme.of(context);
        return Dialog(
          insetPadding: const EdgeInsets.all(12),
          constraints: const BoxConstraints(maxWidth: 520),
          child: SingleChildScrollView(
            padding: const EdgeInsets.all(20),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              spacing: 12,
              children: [
                Text('Правила из списка', style: theme.textTheme.titleLarge),
                Wrap(
                  spacing: 8,
                  children: [
                    for (final entry in routeActions.entries)
                      ChoiceChip(
                        label: Text(entry.value),
                        selected: entry.key == action,
                        onSelected: (_) => refresh(() {
                          action = entry.key;
                          if (input.isNotEmpty) validate();
                        }),
                      ),
                  ],
                ),
                const Text(
                  'По одному домену или сети CIDR в строке. '
                  'Доменное правило включает поддомены.',
                ),
                TextField(
                  key: const ValueKey('Список адресов'),
                  decoration: const InputDecoration(
                    labelText: 'Список адресов',
                    hintText: 'example.org\n192.0.2.0/24\n2001:db8::/32',
                    floatingLabelBehavior: FloatingLabelBehavior.always,
                  ),
                  autocorrect: false,
                  enableSuggestions: false,
                  minLines: 4,
                  maxLines: 7,
                  onChanged: (value) => refresh(() {
                    input = value;
                    validate();
                  }),
                ),
                if (error != null)
                  Text(error!, style: TextStyle(color: theme.colorScheme.error))
                else
                  Text(
                    [
                      'Правил · ${rules?.length ?? 0} из 500',
                      if (duplicates > 0) 'Повторов пропущено · $duplicates',
                    ].join('   '),
                    style: theme.textTheme.labelLarge,
                  ),
                if (action == 'direct')
                  Text(
                    'Прямой выход может раскрыть ваш IP.',
                    style: TextStyle(color: theme.colorScheme.error),
                  ),
                Wrap(
                  alignment: WrapAlignment.end,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  spacing: 8,
                  children: [
                    TextButton(
                      onPressed: () => Navigator.pop(context),
                      child: const Text('Отмена'),
                    ),
                    FilledButton(
                      onPressed: rules == null
                          ? null
                          : () => Navigator.pop(context, rules),
                      child: const Text('Продолжить'),
                    ),
                  ],
                ),
              ],
            ),
          ),
        );
      },
    ),
  );
}
