import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:velum/client.dart';

void main() {
  final original = utf8.encode(jsonEncode({
    'version': 1,
    'profiles': [
      {'uri': 'trojan://synthetic@192.0.2.1:443', 'name': 'Первый'},
    ],
    'settings': {'mtu': 1350},
  }));

  for (final written in [0, 12]) {
    test('v1 backup resumes after $written bytes', () async {
      final directory = await Directory.systemTemp.createTemp('velum-v1-');
      addTearDown(() => directory.delete(recursive: true));
      final store = File('${directory.path}/profiles.json');
      final backup = File('${directory.path}/profiles.v1.backup.json');
      await store.writeAsBytes(original);
      // The previous launch opened the backup and stopped before flush.
      await backup.writeAsBytes(original.sublist(0, written));

      final client = VelumClient.android(
        directory: directory,
        request: (_, _) async => {'state': 'disconnected'},
      );
      addTearDown(() async {
        await client.shutdown();
        client.dispose();
      });
      await client.initialize();

      expect(client.profiles.single.name, 'Первый');
      expect(client.settings['mtu'], 1350);
      expect(jsonDecode(await store.readAsString())['version'], 2);
      expect(await backup.readAsBytes(), original);
    });
  }
}
