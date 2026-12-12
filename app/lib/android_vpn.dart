import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';

import 'client.dart';

const _vpn = MethodChannel('app.velum/vpn');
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
  return VelumClient.android(directory: Directory(path), request: _request);
}

Future<Map<String, dynamic>> _request(
  String method,
  Map<String, dynamic>? body,
) async {
  final String? response;
  try {
    response = await _vpn.invokeMethod<String>(method, jsonEncode(body ?? {}));
  } on PlatformException catch (error) {
    if (error.code == 'permission_denied') {
      throw const FormatException('Android не разрешил подключение VPN.');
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
      if (method == 'logs' || method == 'geodata' || method == 'routes') {
        if (data['entries'] is List) return data;
      } else if (_states.contains(data['state']) &&
          data['mode'] is String? &&
          data['error'] is String? &&
          data['activeProfile'] is String? &&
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
