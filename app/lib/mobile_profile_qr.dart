import 'package:flutter/material.dart';

import 'client.dart';
import 'profile_qr_dialog.dart';

class MobileProfileQr extends StatefulWidget {
  const MobileProfileQr({
    super.key,
    required this.client,
    required this.profile,
  });

  final VelumClient client;
  final Profile profile;

  @override
  State<MobileProfileQr> createState() => _MobileProfileQrState();
}

class _MobileProfileQrState extends State<MobileProfileQr> {
  bool invalid = false;
  late final AppLifecycleListener lifecycle;
  Key consentKey = UniqueKey();

  int get currentIndex {
    final index = widget.client.indexOf(widget.profile);
    if (index < 0) return -1;
    final current = widget.client.profiles[index];
    return current.uri == widget.profile.uri &&
            current.name == widget.profile.name
        ? index
        : -1;
  }

  @override
  void initState() {
    super.initState();
    // Discard a press begun before focus was lost, even if the app resumes
    // before Flutter paints the hidden dialog.
    lifecycle = AppLifecycleListener(
      onInactive: () => setState(() => consentKey = UniqueKey()),
    );
    widget.client.addListener(checkProfile);
    checkProfile();
  }

  @override
  void didUpdateWidget(MobileProfileQr oldWidget) {
    super.didUpdateWidget(oldWidget);
    final changedClient = oldWidget.client != widget.client;
    if (changedClient) {
      oldWidget.client.removeListener(checkProfile);
      widget.client.addListener(checkProfile);
    }
    if (changedClient || oldWidget.profile != widget.profile) {
      invalid = false;
      checkProfile();
    }
  }

  @override
  void dispose() {
    widget.client.removeListener(checkProfile);
    lifecycle.dispose();
    super.dispose();
  }

  void checkProfile() {
    if (!invalid && currentIndex < 0) setState(() => invalid = true);
  }

  String? export() {
    final index = currentIndex;
    if (index >= 0) return widget.client.exportProfile(index);
    checkProfile();
    return null;
  }

  @override
  Widget build(BuildContext context) {
    if (invalid) {
      return prompt(
        context,
        null,
        'Профиль изменился или удалён. Выберите сервер заново.',
      );
    }
    return ProfileQrDialog(
      key: ValueKey((widget.client, widget.profile)),
      load: export,
      semanticsLabel: 'QR-код профиля',
      prompt: prompt,
    );
  }

  Widget prompt(BuildContext context, VoidCallback? reveal, String? error) {
    final confirm = reveal != null;
    final key = consentKey;
    final close = TextButton(
      style: TextButton.styleFrom(minimumSize: const Size.square(48)),
      onPressed: () {
        if (context.mounted && ModalRoute.isCurrentOf(context) == true) {
          Navigator.pop(context);
        }
      },
      child: Text(confirm ? 'Отмена' : 'Закрыть'),
    );
    return Dialog(
      insetPadding: const EdgeInsets.all(12),
      constraints: const BoxConstraints(maxWidth: 420),
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: SingleChildScrollView(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(
                confirm ? 'Показать QR-код?' : 'QR-код недоступен',
                style: Theme.of(context).textTheme.titleLarge,
              ),
              const SizedBox(height: 12),
              Text(
                error ?? 'Код содержит данные доступа к серверу. Любой, кто его отсканирует, сможет подключиться.',
              ),
              const SizedBox(height: 16),
              if (confirm)
                FilledButton(
                  key: key,
                  onPressed: () {
                    if (mounted && key == consentKey) reveal();
                  },
                  child: const Text('Показать'),
                ),
              close,
            ],
          ),
        ),
      ),
    );
  }
}
