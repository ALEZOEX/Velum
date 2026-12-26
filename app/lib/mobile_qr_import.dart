import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'client.dart';
import 'desktop_qr.dart' show desktopQrError;
import 'imports.dart' show parseProfile;

const _channel = MethodChannel('app.velum/vpn');
// Camera and file selection have separate Android callbacks. A second
// import dialog can also open while the first is still saving.
final _qrInProgress = Expando<bool>();
const _invalid = FormatException(
  'Нужен один QR-код сервера или HTTPS-подписки.',
);
final _unsafeDisplay = RegExp(
  r'[\x00-\x1f\x7f-\x9f\u061c\u200b\u200e\u200f\u2028-\u202e\u2066-\u2069\ufeff\ufffd]',
);

bool get _inBackground {
  final state = WidgetsBinding.instance.lifecycleState;
  return state != null && state != AppLifecycleState.resumed;
}

void _finishConfirmation(BuildContext context, bool accepted) {
  // A second tap can arrive while the confirmation is animating out.
  if (!context.mounted || ModalRoute.isCurrentOf(context) != true) return;
  Navigator.pop(context, accepted);
}

// The payload remains local to this operation and is never placed in an
// editable field, accessibility label, error message or platform log.
Future<bool> importMobileQr(
  BuildContext context,
  VelumClient client, {
  bool camera = false,
  Future<String?> Function()? readDesktopFile,
}) async {
  if (!context.mounted || _inBackground || _qrInProgress[client] == true) {
    return false;
  }
  _qrInProgress[client] = true;
  try {
    return await _readQr(context, client, camera, readDesktopFile);
  } finally {
    _qrInProgress[client] = null;
  }
}

Future<bool> _readQr(
  BuildContext context,
  VelumClient client,
  bool camera,
  Future<String?> Function()? readDesktopFile,
) async {
  final route = ModalRoute.of(context);
  if (route?.isCurrent != true) return false;
  final String? text;
  try {
    text = readDesktopFile == null
        ? await _channel.invokeMethod<String>(camera ? 'scanQr' : 'pickQr')
        : await readDesktopFile();
  } catch (error) {
    if (!context.mounted || route?.isCurrent != true) return false;
    if (readDesktopFile != null) throw desktopQrError;
    if (error is PlatformException && error.code == 'qr_busy') {
      throw const FormatException(
        'Уже идёт чтение QR-кода. Дождитесь завершения и повторите попытку.',
      );
    }
    if (camera) {
      throw const FormatException(
        'Камера недоступна. Проверьте разрешение или выберите QR из файла.',
      );
    }
    throw const FormatException(
      'Не удалось прочитать QR-код. Обрежьте снимок так, чтобы остался один код с белой рамкой. '
      'Выберите локальный PNG, JPEG или WebP до 8 МиБ. '
      'Каждая сторона от 21 до 4096 пикселей, всего до 8 388 608 пикселей.',
    );
  }
  if (text == null || !context.mounted || route?.isCurrent != true) {
    return false;
  }
  final preview = describeMobileQr(text);
  final host = preview.subscriptionHost;
  final confirmed = await showDialog<bool>(
    context: context,
    builder: (context) => AlertDialog(
      scrollable: true,
      title: Text(host != null ? 'Загрузить подписку?' : 'Добавить сервер?'),
      content: Text(
        host != null
            ? 'Velum отправит HTTPS-запрос на $host и загрузит список серверов. Продолжайте, только если доверяете провайдеру.'
            : 'Обнаружен профиль ${preview.protocol}. Данные доступа скрыты. Сервер будет добавлен без подключения.',
      ),
      actions: [
        TextButton(
          onPressed: () => _finishConfirmation(context, false),
          child: const Text('Отмена'),
        ),
        FilledButton(
          onPressed: () => _finishConfirmation(context, true),
          child: Text(host != null ? 'Загрузить' : 'Добавить'),
        ),
      ],
    ),
  );
  // Android may return the picker result before the app resumes. Check
  // activity at confirmation time, before starting any subscription request.
  if (confirmed != true ||
      !context.mounted ||
      route?.isCurrent != true ||
      _inBackground) {
    return false;
  }
  try {
    await client.importText(text);
    return true;
  } catch (_) {
    throw FormatException(
      host != null
          ? 'Не удалось загрузить подписку. Проверьте ссылку и подключение.'
          : 'Не удалось сохранить сервер из QR-кода.',
    );
  }
}

({String? protocol, String? subscriptionHost}) describeMobileQr(String text) {
  try {
    if (text.isEmpty ||
        utf8.encode(text).length > 2953 ||
        _unsafeDisplay.hasMatch(text) ||
        RegExp(r'[\s\u200c\u200d\\]').hasMatch(text) ||
        RegExp(r'%(?:00|0a|0d)', caseSensitive: false).hasMatch(text) ||
        '://'.allMatches(text).length != 1) {
      throw _invalid;
    }
    final uri = Uri.parse(text);
    if (uri.scheme == 'https') {
      // Refuse ambiguous proxy links, escaped authorities, IP literals,
      // embedded credentials (including an empty user), and fragments.
      final authority = RegExp(
        r'^https://([A-Za-z0-9.-]+)(?::([0-9]{1,5}))?(?:[/?]|$)',
      ).firstMatch(text);
      final host = uri.host;
      final labels = host.split('.');
      final label = RegExp(r'^[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?$');
      if (authority?.group(1)?.toLowerCase() != host ||
          uri.userInfo.isNotEmpty ||
          uri.hasFragment ||
          uri.port < 1 ||
          uri.port > 65535 ||
          host.length > 253 ||
          labels.length < 2 ||
          !labels.every(label.hasMatch) ||
          !RegExp(r'^[a-z]').hasMatch(labels.last) ||
          const {'localhost', 'local'}.contains(labels.last)) {
        throw _invalid;
      }
      return (
        protocol: null,
        subscriptionHost: uri.hasPort ? '$host:${uri.port}' : host,
      );
    }
    if (!text.startsWith('${uri.scheme}://') || uri.scheme == 'http') {
      throw _invalid;
    }
    final profile = parseProfile(text);
    // Display names may be percent-escaped or inside a Base64 VMess JSON
    // object. Check the actual strings that the server list will show.
    if (_unsafeDisplay.hasMatch(profile.name) ||
        _unsafeDisplay.hasMatch(profile.server)) {
      throw _invalid;
    }
    return (protocol: profile.protocol, subscriptionHost: null);
  } catch (_) {
    // URI and JSON parser exceptions may contain credentials.
    throw _invalid;
  }
}
