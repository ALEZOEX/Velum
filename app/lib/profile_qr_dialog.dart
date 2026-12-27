import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:qr_flutter/qr_flutter.dart';

import 'mobile_private_screen.dart';

/// Loads the profile only after consent and forgets the code when covered.
class ProfileQrDialog extends StatefulWidget {
  const ProfileQrDialog({
    super.key,
    required this.load,
    required this.semanticsLabel,
    required this.prompt,
  });

  final String? Function() load;
  final String semanticsLabel;
  final Widget Function(BuildContext, VoidCallback? reveal, String? error)
  prompt;

  @override
  State<ProfileQrDialog> createState() => _ProfileQrDialogState();
}

class _ProfileQrDialogState extends State<ProfileQrDialog> {
  late final AppLifecycleListener lifecycle;
  QrCode? code;
  String? error;

  @override
  void initState() {
    super.initState();
    lifecycle = AppLifecycleListener(
      onStateChange: (state) {
        setState(() {
          if (state != AppLifecycleState.resumed) code = null;
        });
      },
    );
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    // A second dialog can cover this one without pausing the app.
    if (ModalRoute.isCurrentOf(context) != true) code = null;
  }

  @override
  void dispose() {
    lifecycle.dispose();
    super.dispose();
  }

  void reveal() {
    if (!mounted ||
        ModalRoute.isCurrentOf(context) != true ||
        WidgetsBinding.instance.lifecycleState != AppLifecycleState.resumed ||
        code != null ||
        error != null) {
      return;
    }
    try {
      final text = widget.load();
      if (text == null) return;
      final data = utf8.encode(text);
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
          semanticsLabel: widget.semanticsLabel,
        ),
      );
    },
  );

  @override
  Widget build(BuildContext context) {
    // The prompt itself may contain the readable routing profile.
    if (ModalRoute.isActiveOf(context) == false ||
        ModalRoute.isCurrentOf(context) != true ||
        WidgetsBinding.instance.lifecycleState != AppLifecycleState.resumed) {
      return const SizedBox.shrink();
    }
    final qr = code;
    if (qr == null) {
      return widget.prompt(context, error == null ? reveal : null, error);
    }
    final dialog = PopScope(
      onPopInvokedWithResult: (popped, _) {
        // The route stays mounted during the exit animation, including Back.
        if (popped && code != null) setState(() => code = null);
      },
      child: Dialog(
        insetPadding: const EdgeInsets.all(12),
        constraints: const BoxConstraints(maxWidth: 420),
        child: Padding(
          padding: const EdgeInsets.all(16),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Flexible(child: image(qr)),
              const SizedBox(height: 8),
              TextButton(
                style: TextButton.styleFrom(minimumSize: const Size.square(48)),
                onPressed: () {
                  if (context.mounted &&
                      ModalRoute.isCurrentOf(context) == true) {
                    Navigator.pop(context);
                  }
                },
                child: const Text('Закрыть'),
              ),
            ],
          ),
        ),
      ),
    );
    return mobilePrivateScreen(dialog);
  }
}
