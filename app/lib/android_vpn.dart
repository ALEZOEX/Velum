import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';

import 'client.dart';

const _vpn = MethodChannel('app.velum/vpn');
const _apps = MethodChannel('app.velum/apps');
final _sourceMarker = RegExp(r'^(?:local|[0-9a-f]{16})$');
const _states = {
  'disconnected',
  'connecting',
  'running',
  'reconnecting',
  'disconnecting',
  'error',
};

Future<VelumClient> createAndroidClient() async {
  final path = await _vpn.invokeMethod<String>('directory');
  if (path == null || !Directory(path).isAbsolute) {
    throw const FileSystemException('Каталог Velum недоступен.');
  }
  return VelumClient.android(
    directory: Directory(path),
    request: _request,
    pickWireGuard: _pickWireGuard,
  );
}

Future<String?> _pickWireGuard() async {
  try {
    return await _vpn.invokeMethod<String>('pickWireGuard');
  } catch (_) {
    throw const FormatException(
      'Не удалось прочитать файл. Выберите локальный .conf в UTF-8 до 64 КиБ.',
    );
  }
}

Future<Map<String, dynamic>> _request(
  String method,
  Map<String, dynamic>? body,
) async {
  if (method == 'validateAppScope') {
    await _apps.invokeMethod<void>('validate', body);
    return const {'valid': true};
  }
  final wireGuardConnect =
      method == 'connect' &&
      (body?['uri'] as String?)?.startsWith('wireguard://') == true;
  if (wireGuardConnect) {
    // Check before Android asks for VPN consent. The service checks the
    // policy again when establishing or replacing the tunnel.
    final String? mode;
    try {
      mode = await _apps.invokeMethod<String>('mode');
    } catch (_) {
      throw const FormatException(
        'Не удалось проверить режим приложений VPN. Повторите попытку.',
      );
    }
    if (mode != 'all') {
      throw const FormatException(
        'Для WireGuard выберите «Все приложения» в настройках VPN.',
      );
    }
  }
  final String? response;
  try {
    response = await _vpn.invokeMethod<String>(
      method,
      switch (method) {
        'endpointPing' => null,
        'proxyCheck' || 'cancelProxyCheck' => body,
        _ => jsonEncode(body ?? {}),
      },
    );
  } on PlatformException catch (error) {
    if ((method == 'endpointPing' || method == 'proxyCheck') &&
        error.code == 'unsupported') {
      throw UnsupportedError(method);
    }
    if (error.code == 'permission_denied') {
      throw const FormatException('Android не разрешил подключение VPN.');
    }
    if (wireGuardConnect) {
      throw const FormatException(
        'Не удалось подключить WireGuard. Проверьте профиль и настройки VPN.',
      );
    }
    if (method == 'wireguard') {
      throw const FormatException(
        'Проверьте .conf WireGuard. Нужен один пир с IP-адресом и один DNS внутри AllowedIPs.',
      );
    }
    if (error.code == 'vpn_error' && error.message?.isNotEmpty == true) {
      throw FormatException(error.message!);
    }
    throw const FormatException('Не удалось выполнить команду VPN.');
  }
  // Avoid surfacing a JSON decoder exception containing the raw response.
  try {
    final data = jsonDecode(response ?? '');
    if (data is Map<String, dynamic>) {
      if (method == 'endpointPing' || method == 'proxyCheck') {
        if (data.length == 1 && data['latencyMs'] is int) return data;
      } else if (method == 'cancelProxyCheck') {
        if (data.length == 1 && data['cancelled'] == true) return data;
      } else if (method == 'wireguard') {
        if (data.length == 1 && data['endpoint'] is String) return data;
      } else if (method == 'forgetWireGuard' || method == 'forgetSource') {
        if (data.length == 1 && data['forgotten'] == true) return data;
      } else if (method == 'geodata' || method == 'geodata/import') {
        if (data.length == 1 && data['error'] is String) return data;
        if (!data.containsKey('error') && data['entries'] is List) return data;
      } else if (method == 'logs' || method == 'routes') {
        if (data['entries'] is List) return data;
      } else if (_states.contains(data['state']) &&
          data['mode'] is String? &&
          data['error'] is String? &&
          data['activeProfile'] is String? &&
          (!data.containsKey('requestCommitted') ||
              (method == 'connect' &&
                  data['requestCommitted'] == true &&
                  data['state'] == 'reconnecting' &&
                  data['scopeInvalid'] != true &&
                  (data['activeProfile'] as String?)?.isNotEmpty == true)) &&
          data['verified'] is bool? &&
          data['latencyMs'] is int? &&
          (!data.containsKey('activeSource') ||
              (data['activeSource'] is String &&
                  _sourceMarker.hasMatch(data['activeSource'] as String))) &&
          data['uptimeSeconds'] is int? &&
          data['uploadTotal'] is int? &&
          data['downloadTotal'] is int?) {
        return data;
      }
    }
  } on FormatException {
    // Handle malformed JSON like any other invalid response.
  }
  throw const FormatException('Некорректный ответ службы VPN.');
}
