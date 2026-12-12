import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'client.dart';
import 'imports.dart' show parseProfile;

const _channel = MethodChannel('app.velum/vpn');
const _invalid = FormatException(
  'Выберите изображение с одним QR-кодом сервера или HTTPS-подписки.',
);

// The payload remains local to this operation and is never placed in an
// editable field, accessibility label, error message or platform log.
Future<bool> importMobileQr(
  BuildContext context,
  VelumClient client, {
  bool camera = false,
}) async {
  final route = ModalRoute.of(context);
  final String? text;
  try {
    text = await _channel.invokeMethod<String>(camera ? 'scanQr' : 'pickQr');
  } catch (_) {
    if (camera) {
      throw const FormatException(
        'Камера недоступна. Проверьте разрешение или выберите QR из файла.',
      );
    }
    throw const FormatException(
      'Не удалось прочитать QR-код. Выберите локальный PNG, JPEG или WebP до 8 МБ.',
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
          onPressed: () => Navigator.pop(context, false),
          child: const Text('Отмена'),
        ),
        FilledButton(
          onPressed: () => Navigator.pop(context, true),
          child: Text(host != null ? 'Загрузить' : 'Добавить'),
        ),
      ],
    ),
  );
  if (confirmed != true || !context.mounted || route?.isCurrent != true) {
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
        RegExp(
          r'[\s\x00-\x1f\x7f-\x9f\u200b-\u200f\u202a-\u202e\u2066-\u2069\ufffd\\]',
        ).hasMatch(text) ||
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
    return (protocol: profile.protocol, subscriptionHost: null);
  } catch (_) {
    // URI and JSON parser exceptions may contain credentials.
    throw _invalid;
  }
}
