import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'client.dart';
import 'imports.dart';
import 'mobile_actions.dart';

// Reuse Android's local-only picker without creating a cached file. Its
// profile limit is larger, so check the backup byte limit before decoding.
Future<String?> _pickBackup() async {
  final bytes = await const MethodChannel('app.velum/vpn')
      .invokeMethod<Uint8List>('pickProfiles');
  if (bytes == null) return null;
  if (bytes.isEmpty || bytes.length > 4 * maxImportBytes) {
    throw const FormatException();
  }
  final source = utf8.decode(bytes);
  final document = jsonDecode(source);
  if (document is! Map ||
      document['format'] != 'velum-backup' ||
      document['profiles'] is! List) {
    throw const FormatException();
  }
  return source;
}

class MobileBackup extends StatefulWidget {
  const MobileBackup({super.key, required this.client});

  final VelumClient client;

  @override
  State<MobileBackup> createState() => _MobileBackupState();
}

class _MobileBackupState extends State<MobileBackup> {
  bool pending = false;
  bool saving = false;
  String? feedback;

  String? get blocked {
    final client = widget.client;
    if (client.busy) return 'Дождитесь завершения операции.';
    if (client.state == 'offline') return 'Дождитесь проверки состояния VPN.';
    if (!client.canChangeSourcePolicy || client.profileSelectionLocked) {
      return 'Сначала отключите VPN.';
    }
    return null;
  }

  Future<bool?> confirm() => showDialog<bool>(
    context: context,
    builder: (context) {
      void finish(bool confirmed) {
        if (ModalRoute.of(context)?.isCurrent == true) {
          Navigator.pop(context, confirmed);
        }
      }

      return AlertDialog(
        scrollable: true,
        title: const Text('Восстановить данные?'),
        content: const Text(
          'Копия заменит профили, подписки и настройки. Отменить замену нельзя. '
          'Используйте только свою копию. В ней могут быть пароли и ключи.\n\n'
          'Автоподключение выключится. Пока вы заново не примете правила '
          'подписки, действуют общие правила и прямые исключения из копии. '
          'Перед подключением проверьте выбор приложений.',
        ),
        actions: [
          TextButton(
            onPressed: () => finish(false),
            child: const Text('Отмена'),
          ),
          FilledButton(
            onPressed: () => finish(true),
            child: const Text('Восстановить'),
          ),
        ],
      );
    },
  );

  Future<void> restore() async {
    if (pending || blocked != null) return;
    final client = widget.client;
    final route = ModalRoute.of(context);
    bool current() =>
        mounted && route?.isCurrent == true && widget.client == client;
    setState(() {
      pending = true;
      feedback = null;
    });
    try {
      final source = await _pickBackup();
      if (source == null || !current() || blocked != null) return;
      if (await confirm() != true || !current() || blocked != null) return;
      setState(() => saving = true);
      await client.restoreBackup(source);
      feedback = 'Резервная копия восстановлена';
    } catch (_) {
      // Neither provider failures nor validation errors are safe to display.
      feedback = saving
          ? 'Не удалось восстановить данные. Проверьте совместимость копии с Android.'
          : 'Выберите резервную копию Velum в формате JSON до 4 МиБ.';
    } finally {
      if (mounted) {
        setState(() {
          pending = false;
          saving = false;
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) => PopScope(
    canPop: !saving,
    child: Scaffold(
      appBar: AppBar(title: const Text('Резервная копия')),
      body: SafeArea(
        child: Align(
          alignment: Alignment.topCenter,
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 560),
            child: ListenableBuilder(
              listenable: widget.client,
              builder: (context, _) {
                final reason = blocked;
                final message = saving ? 'Восстановление…' : reason ?? feedback;
                return ListView(
                  padding: const EdgeInsets.all(16),
                  children: [
                    const MobileCard(
                      child: Padding(
                        padding: EdgeInsets.all(16),
                        child: Text(
                          'Выберите локальный файл резервной копии Velum '
                          'в формате JSON до 4 МиБ. Копии с профилями '
                          'WireGuard на Android не поддерживаются.',
                        ),
                      ),
                    ),
                    const SizedBox(height: 16),
                    FilledButton(
                      onPressed: pending || reason != null ? null : restore,
                      child: const Text(
                        'Восстановить из файла',
                        textAlign: TextAlign.center,
                      ),
                    ),
                    if (message != null) ...[
                      const SizedBox(height: 12),
                      Semantics(
                        liveRegion: true,
                        child: Text(message, textAlign: TextAlign.center),
                      ),
                    ],
                  ],
                );
              },
            ),
          ),
        ),
      ),
    ),
  );
}
