import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:qr_flutter/qr_flutter.dart';

import 'client.dart';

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
  late final AppLifecycleListener lifecycle;
  QrCode? code;
  String? error;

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
    lifecycle = AppLifecycleListener(
      onStateChange: (state) {
        if (state != AppLifecycleState.resumed && code != null) {
          setState(() => code = null);
        }
      },
    );
    widget.client.addListener(checkProfile);
    checkProfile();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    // A second dialog can cover this one without pausing the app.
    if (ModalRoute.isCurrentOf(context) != true) code = null;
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
      code = null;
      error = null;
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
    if (error == null && currentIndex < 0) {
      setState(() {
        code = null;
        error = 'Профиль изменился или удалён. Выберите сервер заново.';
      });
    }
  }

  void reveal() {
    if (!mounted ||
        ModalRoute.isCurrentOf(context) != true ||
        WidgetsBinding.instance.lifecycleState != AppLifecycleState.resumed ||
        code != null ||
        error != null) {
      return;
    }
    final index = currentIndex;
    if (index < 0) return checkProfile();
    try {
      final data = utf8.encode(widget.client.exportProfile(index));
      // QR version 40-L, byte mode. qr_flutter can defer overflow until paint.
      if (data.length > 2953) {
        setState(() => error = 'Профиль слишком длинный для QR-кода.');
        return;
      }
      final qr = QrCode.fromUint8List(
        data: data,
        errorCorrectLevel: QrErrorCorrectLevel.L,
      );
      setState(() => code = qr);
    } catch (_) {
      setState(() => error = 'Не удалось создать QR-код.');
    }
  }

  Widget image(QrCode qr) => LayoutBuilder(
    builder: (context, bounds) {
      // qr_flutter rounds modules to half a logical pixel. Round down
      // to keep a white border of four modules on each side.
      final modules = qr.moduleCount + 8;
      final unit = (2 * bounds.biggest.shortestSide / modules).floor() / 2;
      if (unit == 0) return const Text('Увеличьте окно для показа QR-кода.');
      return Center(
        heightFactor: 1,
        child: QrImageView.withQr(
          qr: qr,
          size: modules * unit,
          padding: EdgeInsets.all(4 * unit),
          backgroundColor: Colors.white,
          semanticsLabel: 'QR-код профиля',
        ),
      );
    },
  );

  @override
  Widget build(BuildContext context) {
    if (ModalRoute.isActiveOf(context) == false) return const SizedBox.shrink();
    final qr = code;
    final confirm = qr == null && error == null;
    final close = TextButton(
      style: TextButton.styleFrom(minimumSize: const Size.square(48)),
      onPressed: () {
        if (context.mounted && ModalRoute.isCurrentOf(context) == true) {
          Navigator.pop(context);
        }
      },
      child: Text(confirm ? 'Отмена' : 'Закрыть'),
    );
    final dialog = Dialog(
      insetPadding: const EdgeInsets.all(12),
      constraints: const BoxConstraints(maxWidth: 420),
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: qr != null
            ? Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Flexible(child: image(qr)),
                  const SizedBox(height: 8),
                  close,
                ],
              )
            : SingleChildScrollView(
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
                        onPressed: reveal,
                        child: const Text('Показать'),
                      ),
                    close,
                  ],
                ),
              ),
      ),
    );
    return PopScope(
      onPopInvokedWithResult: (popped, _) {
        // The route stays mounted during the exit animation, including Back.
        if (popped && code != null) setState(() => code = null);
      },
      child: dialog,
    );
  }
}
