import 'dart:async';
import 'dart:io';

import 'package:file_selector/file_selector.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'arena_icons.dart';
import 'client.dart';
import 'import_preview.dart';
import 'imports.dart' show maxImportBytes;
import 'mobile_qr_import.dart';
import 'wireguard.dart';

Future<bool?> showArenaImport(
  BuildContext context,
  VelumClient client, {
  bool scan = false,
}) => showDialog<bool>(
  context: context,
  barrierColor: Colors.black.withValues(alpha: .75),
  builder: (_) => ArenaImport(client: client, scan: scan),
);

class ArenaImport extends StatefulWidget {
  const ArenaImport({super.key, required this.client, this.scan = false});
  final VelumClient client;
  final bool scan;
  @override
  State<ArenaImport> createState() => _ArenaImportState();
}

class _ArenaImportState extends State<ArenaImport> {
  final input = TextEditingController();
  final name = TextEditingController();
  String? error;
  String? wireGuard;

  String draft = '';
  ImportPreview? preview;
  Timer? previewTimer;

  void capture(String value) {
    if (busy) return;
    input.clear();
    updateDraft(value);
  }

  // Keep complete pasted payloads out of the controller, undo history and
  // semantics tree. A new paste replaces the hidden draft.
  TextEditingValue filter(TextEditingValue old, TextEditingValue next) {
    final selection = old.selection;
    final inserted =
        next.text.length -
        old.text.length +
        (selection.isValid ? selection.end - selection.start : 0);
    // Short plain edits can be partial words from an IME. Even the shortest
    // supported Base64 profile spans at least three groups of four.
    final pasted =
        inserted > 1 &&
        (next.text.length >= 12 || next.text.contains(RegExp(r'[:{\[]')));
    updateDraft(next.text, typing: !pasted);
    return pasted || draft.isEmpty ? TextEditingValue.empty : next;
  }

  void updateDraft(String value, {bool typing = false}) {
    previewTimer?.cancel();
    final secret = isWireGuardText(value);
    setState(() {
      error = secret && mobile ? wireGuardFileOnly : null;
      wireGuard = secret && !mobile ? value : null;
      draft = secret ? '' : value;
      preview = null;
    });
    if (draft.trim().isEmpty) return;
    if (typing) {
      previewTimer = Timer(
        const Duration(milliseconds: 300),
        () => inspect(value),
      );
    } else {
      inspect(value);
    }
  }

  Future<void> inspect(String value) async {
    ImportPreview result;
    try {
      final parsed = await parseImportDraft(value);
      if (!mounted || draft != value) return;
      result = parsed == null
          ? ImportPreview.subscription
          : ImportPreview.local(parsed, widget.client.profiles);
    } catch (_) {
      result = ImportPreview.invalid;
    }
    if (mounted && draft == value) setState(() => preview = result);
  }

  bool busy = false;
  bool get mobile => widget.client.androidVpn;
  @override
  void initState() {
    super.initState();
    if (widget.scan && !mobile) {
      WidgetsBinding.instance.addPostFrameCallback((_) => pick(qr: true));
    }
  }

  @override
  void dispose() {
    previewTimer?.cancel();
    input.dispose();
    name.dispose();
    super.dispose();
  }

  Future<bool> pickWireGuard() async {
    final route = ModalRoute.of(context);
    bool current() => mounted && route?.isCurrent == true;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        scrollable: true,
        title: const Text('WireGuard'),
        content: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(
              'UDP · один пир · IP-адрес',
              style: Theme.of(context).textTheme.labelLarge
                  ?.copyWith(color: Theme.of(context).colorScheme.primary),
            ),
            const SizedBox(height: 12),
            const Text(
              'Выберите локальный .conf в UTF-8 до 64 КиБ. В файле есть закрытый ключ. '
              'Velum сохранит его в данных приложения. Не передавайте файл другим.',
            ),
            const SizedBox(height: 12),
            const Text(
              'Для подключения нужны IPv6 и режим «Все приложения» без прямых правил и исключений. '
              'DNS берётся из файла. Трафик вне AllowedIPs блокируется.',
            ),
          ],
        ),
        actions: [
          FilledButton(
            style: FilledButton.styleFrom(
              minimumSize: const Size.fromHeight(48),
            ),
            onPressed: () => Navigator.pop(context, true),
            child: const Text('Выбрать .conf'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Отмена'),
          ),
        ],
      ),
    );
    if (confirmed != true || !current()) return false;
    return widget.client.importWireGuardFile(current: current);
  }

  Future<void> pickMobile({bool camera = false, bool wg = false}) async {
    if (busy) return;
    setState(() {
      busy = true;
      error = null;
    });
    try {
      final imported = wg
          ? await pickWireGuard()
          : await importMobileQr(context, widget.client, camera: camera);
      if (imported && mounted && ModalRoute.of(context)?.isCurrent == true) {
        final client = widget.client;
        final ready = wg && !client.running && !client.profileSelectionLocked;
        if (wg && !ready) {
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(
              content: Text('Профиль WireGuard добавлен в «Серверы».'),
            ),
          );
        }
        Navigator.pop(context, ready);
      }
    } catch (e) {
      if (mounted) {
        setState(
          () => error = e is FormatException
              ? e.message
              : wg
              ? 'Не удалось импортировать WireGuard.'
              : 'Не удалось импортировать QR-код.',
        );
      }
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  Future<void> pick({bool qr = false}) async {
    try {
      final file = await openFile(
        acceptedTypeGroups: [
          XTypeGroup(
            label: qr ? 'QR изображение' : 'Конфигурация',
            extensions: qr
                ? ['png', 'jpg', 'jpeg', 'webp']
                : ['txt', 'sub', if (!mobile) 'conf', 'json'],
          ),
        ],
      );
      if (file == null) return;
      if (await file.length() > (qr ? 16 * 1024 * 1024 : maxImportBytes)) {
        throw const FormatException('Файл слишком большой.');
      }
      String value;
      if (qr) {
        if (!Platform.isLinux) {
          throw const FormatException(
            'Чтение QR из файла пока доступно на Linux.',
          );
        }
        final result = await Process.run('zbarimg', [
          '--quiet',
          '--raw',
          file.path,
        ]).timeout(const Duration(seconds: 10));
        if (result.exitCode != 0 || '${result.stdout}'.trim().isEmpty) {
          throw const FormatException(
            'QR-код не найден. Для чтения требуется zbarimg.',
          );
        }
        value = '${result.stdout}'.trim();
      } else {
        value = decodeProfileFile(await file.readAsBytes());
      }
      if (mounted) capture(value);
    } catch (e) {
      if (mounted) {
        setState(
          () => error = e is FormatException
              ? e.message
              : 'Не удалось прочитать файл.',
        );
      }
    }
  }

  Future<void> submit() async {
    if (busy || (preview == null && wireGuard == null)) return;
    setState(() {
      busy = true;
      error = null;
    });
    try {
      final title = name.text.trim().isEmpty ? null : name.text.trim();
      final config = wireGuard;
      if (config != null) {
        await widget.client.importWireGuard(config, title: title);
      } else {
        await widget.client.importText(draft, title: title);
      }
      if (!mounted) return;
      final summary = widget.client.lastImportSummary;
      if (mobile && summary.isNotEmpty) {
        ScaffoldMessenger.of(context)
          ..hideCurrentSnackBar()
          ..showSnackBar(SnackBar(content: Text(summary)));
      }
      Navigator.pop(context);
    } catch (e) {
      if (mounted) {
        setState(() {
          error = e is FormatException
              ? e.message
              : 'Не удалось импортировать данные.';
          busy = false;
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final acid = Theme.of(context).colorScheme.primary;
    final summary = preview;
    final isSub = summary?.remote == true;
    final detected =
        wireGuard != null ||
        (summary != null && summary != ImportPreview.invalid);
    final pending = summary == null && draft.trim().isNotEmpty;
    return Dialog(
      backgroundColor: const Color(0xff1a0e31),
      insetPadding: const EdgeInsets.all(16),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(24),
        side: const BorderSide(color: Color(0x38a855f7)),
      ),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 448),
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(20),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Center(
                child: Container(
                  width: 40,
                  height: 4,
                  decoration: BoxDecoration(
                    color: const Color(0x4dc084fc),
                    borderRadius: BorderRadius.circular(4),
                  ),
                ),
              ),
              const SizedBox(height: 12),
              Row(
                children: [
                  Container(
                    width: 48,
                    height: 48,
                    decoration: BoxDecoration(
                      shape: BoxShape.circle,
                      color: acid.withValues(alpha: .1),
                      border: Border.all(
                        color: acid.withValues(alpha: .45),
                        width: 2,
                      ),
                    ),
                    child: Center(
                      child: ArenaGlyph('Link2', size: 20, color: acid),
                    ),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        const Text(
                          'Добавить',
                          style: TextStyle(
                            fontSize: 12,
                            color: Color(0xffb5a1cc),
                          ),
                        ),
                        Text(
                          mobile ? 'Сервер или подписку' : 'Провайдер',
                          style: TextStyle(
                            fontSize: 18,
                            fontWeight: FontWeight.w800,
                            color: acid,
                          ),
                        ),
                      ],
                    ),
                  ),
                  IconButton(
                    tooltip: 'Закрыть импорт',
                    onPressed: busy ? null : () => Navigator.pop(context),
                    icon: const ArenaGlyph('X'),
                  ),
                ],
              ),
              const SizedBox(height: 16),
              if (!mobile || summary != null || pending) ...[
                Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 14,
                    vertical: 12,
                  ),
                  decoration: BoxDecoration(
                    color: const Color(0xa00d061a),
                    borderRadius: BorderRadius.circular(16),
                    border: Border.all(
                      color: detected
                          ? acid.withValues(alpha: .45)
                          : const Color(0x38a855f7),
                    ),
                  ),
                  child: Row(
                    children: [
                      ArenaGlyph(
                        detected ? 'Check' : 'Sparkles',
                        color: detected ? acid : const Color(0xffc084fc),
                        size: 20,
                      ),
                      const SizedBox(width: 12),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            if (summary == null)
                              const Text(
                                'Определение типа',
                                style: TextStyle(
                                  fontSize: 11,
                                  color: Color(0xffb5a1cc),
                                ),
                              ),
                            Text(
                              summary?.title ??
                                  (detected
                                      ? 'Тип определён'
                                      : pending
                                      ? 'Проверяем данные…'
                                      : 'Ожидание ссылки'),
                              style: TextStyle(
                                fontSize: 12,
                                fontWeight: FontWeight.bold,
                                color: detected
                                    ? acid
                                    : const Color(0xffe9d5ff),
                              ),
                            ),
                            if (summary != null && summary.detail.isNotEmpty)
                              Text(
                                summary.detail,
                                style: const TextStyle(fontSize: 12),
                              ),
                            if (summary?.warning case final warning?)
                              Text(
                                warning,
                                style: const TextStyle(
                                  color: Color(0xfffcd34d),
                                  fontSize: 12,
                                ),
                              ),
                          ],
                        ),
                      ),
                      if (summary == null)
                        Text(
                          wireGuard == null ? 'AUTO' : 'WG',
                          style: TextStyle(
                            color: acid,
                            fontSize: 11,
                            fontWeight: FontWeight.w800,
                          ),
                        ),
                    ],
                  ),
                ),
                const SizedBox(height: 16),
              ],
              Row(
                children: [
                  const Expanded(
                    child: Text(
                      'Ссылка',
                      style: TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                  TextButton(
                    onPressed: busy ? null : () => capture(''),
                    child: const Text(
                      'Очистить',
                      style: TextStyle(fontSize: 12),
                    ),
                  ),
                ],
              ),
              if (wireGuard != null)
                const Text(
                  '$wireGuardHint\nКлючи хранятся в локальном профиле и полной резервной копии. Не передавайте эти файлы.',
                )
              else
                TextField(
                  inputFormatters: [TextInputFormatter.withFunction(filter)],
                  key: const ValueKey('arena-import-input'),
                  controller: input,
                  minLines: 3,
                  maxLines: 5,
                  enableSuggestions: false,
                  autocorrect: false,
                  enableIMEPersonalizedLearning: false,
                  readOnly: busy,
                  style: TextStyle(
                    fontFamily: 'ArenaMono',
                    color: acid,
                    fontSize: 12,
                  ),
                  decoration: InputDecoration(
                    hintText: input.text.isEmpty && draft.isNotEmpty
                        ? 'Данные скрыты. Вставьте новые для замены.'
                        : mobile
                        ? 'https://sub..../ваш-ключ или vless://...'
                        : 'Ссылка или WireGuard .conf',
                  ),
                ),
              const SizedBox(height: 12),
              Row(
                children: [
                  for (final item in [
                    ('ClipboardPaste', 'Вставить'),
                    ('FileText', 'Файл'),
                    ('ScanLine', mobile ? 'QR из файла' : 'Сканировать'),
                  ])
                    Expanded(
                      child: Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 3),
                        child: OutlinedButton(
                          onPressed: busy
                              ? null
                              : () async {
                                  if (item.$1 == 'ClipboardPaste') {
                                    final data = await Clipboard.getData(
                                      'text/plain',
                                    );
                                    if (mounted) capture(data?.text ?? '');
                                  } else if (mobile && item.$1 == 'ScanLine') {
                                    await pickMobile();
                                  } else {
                                    await pick(qr: item.$1 == 'ScanLine');
                                  }
                                },
                          style: OutlinedButton.styleFrom(
                            minimumSize: mobile ? const Size(0, 48) : null,
                            padding: const EdgeInsets.symmetric(
                              vertical: 12,
                              horizontal: 2,
                            ),
                          ),
                          child: Row(
                            mainAxisAlignment: MainAxisAlignment.center,
                            children: [
                              ArenaGlyph(item.$1, size: 14, color: acid),
                              const SizedBox(width: 5),
                              Flexible(
                                child: Text(
                                  item.$2,
                                  style: const TextStyle(fontSize: 11),
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),
                ],
              ),
              if (mobile) ...[
                Padding(
                  padding: const EdgeInsets.only(top: 8),
                  child: OutlinedButton.icon(
                    style: OutlinedButton.styleFrom(
                      minimumSize: const Size.fromHeight(48),
                    ),
                    onPressed: busy ? null : () => pickMobile(camera: true),
                    icon: const Icon(Icons.qr_code_scanner),
                    label: const Text('Сканировать камерой'),
                  ),
                ),
                const SizedBox(height: 8),
                OutlinedButton.icon(
                  style: OutlinedButton.styleFrom(
                    minimumSize: const Size.fromHeight(48),
                  ),
                  onPressed: busy ? null : () => pickMobile(wg: true),
                  icon: const Icon(Icons.vpn_key_outlined),
                  label: const Text('WireGuard · .conf'),
                ),
              ],
              if (!mobile || isSub) ...[
                const SizedBox(height: 14),
                const Text(
                  'Название (опционально)',
                  style: TextStyle(fontSize: 12),
                ),
                const SizedBox(height: 6),
                TextField(
                  controller: name,
                  style: const TextStyle(fontSize: 12),
                  decoration: const InputDecoration(
                    hintText: 'Определится автоматически',
                  ),
                ),
              ],
              if (error != null)
                Padding(
                  padding: const EdgeInsets.only(top: 12),
                  child: Text(
                    error!,
                    style: const TextStyle(
                      color: Color(0xfffda4af),
                      fontSize: 12,
                    ),
                  ),
                ),
              const SizedBox(height: 18),
              FilledButton(
                onPressed: busy || (summary == null && wireGuard == null)
                    ? null
                    : submit,
                style: FilledButton.styleFrom(
                  shape: const StadiumBorder(),
                  padding: const EdgeInsets.symmetric(vertical: 14),
                ),
                child: Text(
                  busy
                      ? 'Добавление...'
                      : wireGuard != null
                      ? 'Добавить WireGuard'
                      : isSub
                      ? 'Добавить провайдера'
                      : 'Добавить сервер',
                  style: const TextStyle(
                    fontSize: 14,
                    fontWeight: FontWeight.w800,
                  ),
                ),
              ),
              TextButton(
                onPressed: busy ? null : () => Navigator.pop(context),
                child: const Text('Отмена', style: TextStyle(fontSize: 12)),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
