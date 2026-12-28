import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

/// Wait for the Android window to be protected before painting credentials.
/// Dialogs can overlap during navigation, including their exit animations.
Widget mobilePrivateScreen(Widget child) {
  if (Platform.isAndroid ||
      (kDebugMode &&
          debugDefaultTargetPlatformOverride == TargetPlatform.android)) {
    return _MobilePrivateScreen(child);
  }
  return child;
}

class _MobilePrivateScreen extends StatefulWidget {
  const _MobilePrivateScreen(this.child);

  final Widget child;

  @override
  State<_MobilePrivateScreen> createState() => _MobilePrivateScreenState();
}

class _MobilePrivateScreenState extends State<_MobilePrivateScreen> {
  static const channel = MethodChannel('velum/private_screen');
  static int owners = 0;
  static Future<bool>? protection;

  bool? ready;

  static Future<bool> protect(bool enabled) async {
    try {
      return await channel.invokeMethod<bool>('protect', enabled) == true;
    } catch (_) {
      return false;
    }
  }

  @override
  void initState() {
    super.initState();
    owners++;
    (protection ??= protect(true)).then((value) {
      if (mounted) setState(() => ready = value);
    });
  }

  @override
  void dispose() {
    // MethodChannel preserves FIFO order even if the enable reply is pending.
    if (--owners == 0) {
      protection = null;
      unawaited(protect(false));
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    // A platform reply can arrive during the route's exit animation.
    if (ModalRoute.isActiveOf(context) == false) return const SizedBox.shrink();
    if (ready == true) return widget.child;
    if (ready == null) return const SizedBox.shrink();
    return AlertDialog(
      content: const Text('Не удалось защитить экран. Откройте окно заново.'),
      actions: [
        TextButton(
          onPressed: () => Navigator.maybePop(context),
          child: const Text('Закрыть'),
        ),
      ],
    );
  }
}
