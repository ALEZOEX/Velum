import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:velum/client.dart';
import 'package:velum/wireguard.dart';

const _endpoint = '[2001:db8::1]:51820';
const _prefix = 'wireguard://$_endpoint/';
const _source =
    '\uFEFF# Тест\r\n'
    '\t[interface] # local\r\n'
    'PrivateKey=synthetic-secret\r\n'
    'Address=10.77.0.2/24\r\n'
    'DNS=10.77.0.1\r\n'
    '[Peer]\r\n'
    'PublicKey=synthetic-public\r\n'
    'Endpoint=$_endpoint\r\n'
    'AllowedIPs=10.77.0.0/24\r\n';

String _encode(List<int> bytes) => base64Url.encode(bytes).replaceAll('=', '');

Matcher _redactedError(Object message) => throwsA(
  isA<FormatException>()
      .having((error) => error.source, 'source', isNull)
      .having((error) => error.message, 'message', message),
);

void main() {
  final invalidProfile = _redactedError('Повреждён профиль WireGuard.');
  final invalidReply = _redactedError(
    'Служба не подтвердила профиль WireGuard.',
  );

  test('rejected directives preserve the selected WireGuard profile', () async {
    final directory = Directory.systemTemp.createTempSync('velum-wg-old-');
    addTearDown(() => directory.deleteSync(recursive: true));
    final client = VelumClient(
      directory: directory,
      daemonRequest: (_, body) async {
        if (body?['config'] == _source) return {'endpoint': _endpoint};
        return decodeWireGuardReply(
          400,
          utf8.encode(
            jsonEncode({
              'error': 'Проверьте WireGuard .conf: один Interface и один Peer, ключи, Address и AllowedIPs. Команды и дополнительные параметры запрещены',
            }),
          ),
        );
      },
    );
    addTearDown(client.dispose);
    await client.importWireGuard(_source);
    final previous = client.profiles.single;
    final selected = client.selected;
    final file = File('${directory.path}/profiles.json');
    final before = file.readAsStringSync();
    await expectLater(
      client.importWireGuard('PostUp = synthetic-command\n$_source'),
      throwsA(
        isA<FormatException>()
            .having((error) => error.source, 'source', isNull)
            .having(
              (error) => error.message,
              'message',
              allOf(contains('PostUp'), isNot(contains('synthetic'))),
            ),
      ),
    );
    expect(client.profiles.single == previous, isTrue);
    expect(client.selected, selected);
    expect(file.readAsStringSync() == before, isTrue);
  });

  test(
    'desktop backup preserves BOM, CRLF and fingerprint on revalidation',
    () async {
      final directory = Directory.systemTemp.createTempSync('velum-wg-backup-');
      addTearDown(() => directory.deleteSync(recursive: true));
      var validations = 0;
      final client = VelumClient(
        directory: directory,
        daemonRequest: (method, body) async {
          expect(method, 'wireguard');
          expect(body?['config'] == _source, isTrue);
          validations++;
          return {'endpoint': _endpoint};
        },
      );
      addTearDown(client.dispose);
      await client.importWireGuard(decodeProfileFile(utf8.encode(_source)));
      final original = client.profiles.single;
      final backup = client.exportBackup();
      await client.remove(0);
      await client.restoreBackup(backup);
      expect(validations, 2);
      expect(client.profiles.single.fingerprint, original.fingerprint);
      expect(client.profiles.single.uri == original.uri, isTrue);
    },
  );

  test('the original BOM counts towards the local validation limit', () async {
    final directory = Directory.systemTemp.createTempSync('velum-wg-file-');
    addTearDown(() => directory.deleteSync(recursive: true));
    var validations = 0;
    final client = VelumClient(
      directory: directory,
      daemonRequest: (_, _) async {
        validations++;
        return {'endpoint': _endpoint};
      },
    );
    addTearDown(client.dispose);
    final start = utf8.encode('$_source#');
    final full = [
      ...start,
      ...List.filled(wireGuardLimit - start.length, 0x78),
    ];
    await expectLater(
      client.importWireGuard(decodeProfileFile([...full, 0x78])),
      throwsFormatException,
    );
    expect(validations, 0);
    await client.importWireGuard(decodeProfileFile(full));
    expect(validations, 1);
    expect(client.profiles.single.uri == '$_prefix${_encode(full)}', isTrue);
    expect(
      decodeProfileFile(utf8.encode('\uFEFFhttps://example.test')),
      'https://example.test',
    );
    expect(
      () => decodeProfileFile([...start, 0xff]),
      _redactedError('Проверьте кодировку файла. Нужен UTF-8.'),
    );
  });

  test('only fixed service diagnostics can be shown to the user', () {
    const hint =
        'Для Endpoint WireGuard нужен IP-адрес вне служебной сети Velum и порт';
    List<int> response(String message) =>
        utf8.encode(jsonEncode({'error': message}));
    expect(
      () => decodeWireGuardReply(400, response(hint)),
      _redactedError(hint),
    );
    for (final bytes in [
      response('$hint $_source'),
      utf8.encode(_source),
      [0xff],
    ]) {
      expect(() => decodeWireGuardReply(400, bytes), invalidReply);
    }
  });

  test('peer padding is allowed only around the port separator', () {
    for (final (endpoint, authority) in [
      ('192.0.2.1 \t: 51820', '192.0.2.1:51820'),
      ('[2001:DB8:0::1]\t :\t51820', _endpoint),
    ]) {
      final config = _source.replaceFirst(_endpoint, endpoint);
      final raw = 'wireguard://$authority/${_encode(utf8.encode(config))}';
      expect(wireGuardConfig(raw) == config, isTrue);
    }
  });

  test('private URI must identify the single peer in the file', () {
    String encode(String config) => '$_prefix${_encode(utf8.encode(config))}';
    final alias = _source.replaceFirst(
      'Endpoint=$_endpoint',
      '\teNdPoInT = [2001:0DB8:0:0:0:0:0:1]:51820\t# other $_endpoint',
    );
    expect(wireGuardConfig(encode(alias)) == alias, isTrue);
    final ipv4 = _source.replaceFirst(_endpoint, '192.0.2.1:00080');
    final raw = encode(ipv4).replaceFirst(_endpoint, '192.0.2.1:80');
    expect(wireGuardConfig(raw) == ipv4, isTrue);
    for (final config in [
      _source.replaceFirst(_endpoint, '[2001:db8::1 ]:51820'),
      _source.replaceFirst(_endpoint, '[2001:db8::1]:51 820'),
      _source.replaceFirst(_endpoint, '[2001:db8::2]:51820'),
      _source.replaceFirst(_endpoint, '[2001:db8::1]:51821'),
      _source.replaceFirst('Endpoint=', '#\u2028Endpoint='),
      _source.replaceFirst('[Peer]', '#[Peer]'),
      '${_source}Endpoint=$_endpoint',
      '$_source[Peer]\nEndpoint=$_endpoint',
    ]) {
      final raw = encode(config);
      expect(() => storedWireGuard(raw), invalidProfile);
      expect(() => wireGuardConfig(raw), invalidProfile);
    }
  });

  test('invalid service replies cannot save a private profile', () async {
    final directory = Directory.systemTemp.createTempSync('velum-wg-reply-');
    addTearDown(() => directory.deleteSync(recursive: true));
    for (final reply in [
      {'endpoint': '[2001:db8::2]:51820'},
      {'endpoint': _endpoint, 'extra': _source},
    ]) {
      final client = VelumClient(
        directory: directory,
        daemonRequest: (_, _) async => reply,
      );
      addTearDown(client.dispose);
      await expectLater(client.importWireGuard(_source), throwsFormatException);
      expect(client.profiles, isEmpty);
      expect(File('${directory.path}/profiles.json').existsSync(), isFalse);
    }
  });

  test(
    'WireGuard service errors never enter the UI or change connection state',
    () async {
      final directory = Directory.systemTemp.createTempSync('velum-wg-api-');
      addTearDown(() => directory.deleteSync(recursive: true));
      File('${directory.path}/token').writeAsStringSync('synthetic-token');
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      final client = VelumClient(
        directory: directory,
        apiBase: Uri.parse('http://127.0.0.1:${server.port}/v1/'),
      );
      addTearDown(client.dispose);
      final state = client.state;
      server.listen((request) async {
        await request.drain<void>();
        request.response
          ..statusCode = HttpStatus.badRequest
          ..headers.contentType = ContentType.json
          ..write(jsonEncode({'state': 'running', 'error': _source}));
        await request.response.close();
      });
      await expectLater(client.importWireGuard(_source), invalidReply);
      expect(client.state, state);
      expect(client.message, isNot(contains('synthetic')));
      expect(client.profiles, isEmpty);
    },
    // Never use an existing service token in a test.
    skip:
        Platform.isWindows ||
        Platform.environment.containsKey('VELUM_TOKEN_FILE'),
  );

  test(
    'private URI checks UTF-8 bytes and unpadded Base64URL on every read',
    () {
      final start = utf8.encode('$_source#');
      final full = [
        ...start,
        ...List.filled(wireGuardLimit - start.length, 0x78),
      ];
      final raw = '$_prefix${_encode(full)}';
      final stored = storedWireGuard(raw);
      expect(utf8.encode(wireGuardConfig(stored.uri)), orderedEquals(full));
      for (final invalid in [
        '$_prefix${_encode([...full, 0x78])}',
        '$_prefix${_encode([...start, 0xff])}',
        '$_prefix${_encode(utf8.encode('wireguard://192.0.2.1:51820/QQ'))}',
        '$_prefix${_encode(utf8.encode('synthetic-secret'))}',
        _prefix,
        '${_prefix}A',
        '${raw.substring(0, raw.length - 1)}B',
        '$raw==',
        '$raw?synthetic-secret',
        '$raw#synthetic-secret',
        raw.replaceFirst(_endpoint, 'example.org:51820'),
        raw.replaceFirst(_endpoint, '[2001:db8::1]:0'),
        raw.replaceFirst(_endpoint, '[2001:db8::1%250]:51820'),
        raw.replaceFirst(_endpoint, '192.0.2.1:${'9' * 64}'),
      ]) {
        expect(() => storedWireGuard(invalid), invalidProfile);
        expect(() => wireGuardConfig(invalid), invalidProfile);
      }
    },
  );
}
