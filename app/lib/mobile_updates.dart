import 'dart:async';

import 'package:flutter/foundation.dart' show mapEquals;
import 'package:flutter/material.dart';

import 'android_update_platform.dart';
import 'android_updates.dart';
import 'arena_icons.dart';
import 'client.dart';
import 'mobile_actions.dart';

const _title = 'Обновление Velum';

Future<void> showAndroidUpdates(
  BuildContext context,
  VelumClient client,
  AndroidUpdates updates,
) {
  return Navigator.push<void>(
    context,
    MaterialPageRoute(
      builder: (_) => _UpdatesPage(updates: updates, client: client),
    ),
  );
}

class MobileUpdateEntry extends StatelessWidget {
  const MobileUpdateEntry({
    super.key,
    required this.updates,
    required this.client,
  });

  final AndroidUpdates updates;
  final VelumClient client;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: updates,
    builder: (context, _) => ListTile(
      leading: const ArenaGlyph('RefreshCw', size: 22),
      title: const Text(_title),
      subtitle: Text(
        updates.newer != null
            ? 'Доступна версия ${updates.newer!.version}'
            : updates.release != null
            ? '${updates.ready ? 'Скачана' : 'Доступна'} версия ${updates.release!.version}'
            : 'Проверить версию и настроить загрузку',
      ),
      trailing: const ArenaGlyph('ChevronRight', size: 20),
      onTap: () => showAndroidUpdates(context, client, updates),
    ),
  );
}

class _UpdatesPage extends StatefulWidget {
  const _UpdatesPage({required this.updates, required this.client});
  final AndroidUpdates updates;
  final VelumClient client;
  @override
  State<_UpdatesPage> createState() => _UpdatesPageState();
}

class _UpdatesPageState extends State<_UpdatesPage> {
  AndroidUpdates get updates => widget.updates;
  bool get disconnected =>
      !widget.client.busy && widget.client.state == 'disconnected';
  bool confirming = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) unawaited(updates.resume(openPage: true));
    });
  }

  Future<void> _confirm() async {
    final release = updates.release;
    if (confirming || updates.busy || !disconnected || release == null) return;
    confirming = true;
    try {
      final result = await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          scrollable: true,
          title: const Text('Обновить Velum?'),
          content: Text(
            'Версия ${release.version}. Android повторно проверит пакет '
            'и запросит подтверждение. Приложение закроется на время установки.',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context, false),
              child: const Text('Отмена'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(context, true),
              child: const Text('Продолжить'),
            ),
          ],
        ),
      );
      // A foreground resume can re-read the same APK while the dialog is open.
      if (mounted &&
          result == true &&
          mapEquals(release.metadata, updates.release?.metadata)) {
        await updates.install(disconnected: () => mounted && disconnected);
      }
    } finally {
      confirming = false;
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Scaffold(
      appBar: AppBar(
        title: const Text(_title, maxLines: 1, overflow: TextOverflow.ellipsis),
      ),
      body: SafeArea(
        child: Align(
          alignment: Alignment.topCenter,
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 520),
            child: ListenableBuilder(
              listenable: Listenable.merge([updates, widget.client]),
              builder: (context, _) {
                final release = updates.release;
                final installed = updates.build;
                final newer = updates.newer;
                final hasPermission = installed?.canInstall == true;
                final label = switch (updates.step) {
                  UpdateStep.opening => 'Проверяем установленную версию…',
                  UpdateStep.checking => 'Ищем новые выпуски…',
                  UpdateStep.saving => 'Сохраняем результат проверки…',
                  UpdateStep.downloading => 'Скачиваем APK…',
                  UpdateStep.verifying => 'Проверяем файл и подпись…',
                  UpdateStep.installing => 'Передаём пакет в Android…',
                  UpdateStep.idle when updates.ready => 'Готово к установке',
                  UpdateStep.idle when release != null => 'Доступно обновление',
                  UpdateStep.idle when updates.unavailable =>
                    'Для этой сборки обновление недоступно',
                  _ => 'Версия приложения',
                };
                final progress =
                    updates.step == UpdateStep.downloading && release != null
                    ? updates.received / release.size
                    : null;

                Widget button(String text, VoidCallback? action) =>
                    FilledButton(
                      style: FilledButton.styleFrom(
                        minimumSize: const Size.fromHeight(48),
                      ),
                      onPressed: action,
                      child: Text(text, textAlign: TextAlign.center),
                    );
                return ListView(
                  padding: const EdgeInsets.all(16),
                  children: [
                    MobileCard(
                      selected: updates.ready,
                      child: Padding(
                        padding: const EdgeInsets.all(16),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          spacing: 10,
                          children: [
                            Semantics(
                              liveRegion: true,
                              child: Text(
                                label,
                                style: theme.textTheme.titleMedium,
                              ),
                            ),
                            if (installed != null)
                              Text(
                                'Установлена ${installed.version} · ${installed.abi}',
                              ),
                            if (installed?.version.contains('-preview.') ??
                                false)
                              Text(
                                'Поиск включает новые тестовые версии (preview).',
                                style: theme.textTheme.bodySmall,
                              ),
                            if (release != null)
                              Text(
                                'Новая версия ${release.version} · ${(release.size / (1024 * 1024)).toStringAsFixed(1)} МБ',
                                style: TextStyle(
                                  color: theme.colorScheme.primary,
                                ),
                              ),
                            if (updates.busy)
                              LinearProgressIndicator(value: progress),
                            if (updates.error case final error?)
                              Semantics(
                                liveRegion: true,
                                child: Text(
                                  error,
                                  style: TextStyle(
                                    color: theme.colorScheme.error,
                                  ),
                                ),
                              ),
                            if (updates.note case final note?) Text(note),
                            if (updates.cancellable)
                              OutlinedButton(
                                onPressed: updates.cancel,
                                child: const Text('Отменить'),
                              )
                            else if (!updates.busy && !updates.unavailable) ...[
                              if (updates.ready) ...[
                                if (!disconnected)
                                  const Text('Перед установкой отключите VPN.'),
                                if (!hasPermission)
                                  const Text(
                                    'Разрешите установку из Velum в настройках Android. Затем вернитесь сюда.',
                                  ),
                                if (!hasPermission)
                                  button(
                                    'Разрешить установку',
                                    updates.permission,
                                  )
                                else
                                  button(
                                    'Установить',
                                    disconnected ? _confirm : null,
                                  ),
                                if (newer != null)
                                  OutlinedButton(
                                    onPressed: updates.download,
                                    child: Text(
                                      'Заменить APK и скачать ${newer.version}',
                                      textAlign: TextAlign.center,
                                    ),
                                  ),
                                TextButton(
                                  onPressed: updates.check,
                                  child: const Text('Проверить ещё раз'),
                                ),
                                TextButton(
                                  onPressed: updates.discard,
                                  child: const Text('Удалить скачанный APK'),
                                ),
                              ] else ...[
                                if (release != null)
                                  button('Скачать APK', updates.download),
                                if (release == null)
                                  button(
                                    'Проверить обновления',
                                    installed == null
                                        ? () => updates.resume(openPage: true)
                                        : updates.check,
                                  )
                                else
                                  TextButton(
                                    onPressed: updates.check,
                                    child: const Text('Проверить ещё раз'),
                                  ),
                              ],
                            ],
                          ],
                        ),
                      ),
                    ),
                    if (installed != null) ...[
                      const SizedBox(height: 18),
                      Text(
                        'Автообновление',
                        style: theme.textTheme.titleMedium,
                      ),
                      const SizedBox(height: 8),
                      MobileCard(
                        child: Column(
                          children: [
                            for (final (value, name, hint) in const [
                              (
                                UpdateMode.manual,
                                'Вручную',
                                'Только по кнопке проверки',
                              ),
                              (
                                UpdateMode.notify,
                                'Предлагать обновление',
                                'Проверять раз в сутки при открытии приложения',
                              ),
                              (
                                UpdateMode.unmetered,
                                'Скачивать автоматически',
                                'Проверять раз в сутки. Скачивать только в сети без тарификации',
                              ),
                            ])
                              ListTile(
                                title: Text(name),
                                subtitle: Text(hint),
                                selected: updates.mode == value,
                                trailing: Icon(
                                  updates.mode == value
                                      ? Icons.radio_button_checked
                                      : Icons.radio_button_off,
                                ),
                                enabled: !updates.busy,
                                onTap: () => updates.changeMode(value),
                              ),
                          ],
                        ),
                      ),
                      const SizedBox(height: 12),
                      Text(
                        'Источник — GitHub · ALEZOEX/Velum. Проверка обращается к GitHub без данных подписки. '
                        'Автозагрузка работает, пока Velum открыт. Установка — только с вашим подтверждением.',
                        style: theme.textTheme.bodySmall,
                      ),
                    ],
                  ],
                );
              },
            ),
          ),
        ),
      ),
    );
  }
}
