import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:velum/client.dart';
import 'package:velum/imports.dart';

class _Directory extends Fake implements Directory {
  final temp = Directory.systemTemp.createTempSync('velum-selection-');
  final entered = Completer<void>();
  final release = Completer<void>();

  @override
  String get path => temp.path;

  @override
  Future<Directory> create({bool recursive = false}) async {
    if (!entered.isCompleted) {
      entered.complete();
      await release.future;
    }
    return temp;
  }
}

void main() {
  for (final scenario in ['source', 'target', 'connect', 'refresh', 'valid']) {
    test('automatic selection behind a pending save: $scenario', () async {
      final directory = _Directory();
      final client = VelumClient.android(
        directory: directory,
        request: (_, _) => fail('Unexpected platform call'),
      )..state = 'disconnected';
      addTearDown(() {
        client.dispose();
        directory.temp.deleteSync(recursive: true);
      });
      final source = parseProfile('socks5://first.invalid:1080#First');
      final target = parseProfile('socks5://second.invalid:1080#Second');
      client.profiles.addAll([source, target]);
      final write = client.toggleFavorite(0);
      await directory.entered.future;
      final edit = switch (scenario) {
        'source' => client.edit(0, 'socks5://edited.invalid:1080', 'Edited'),
        'target' => client.edit(1, 'socks5://edited.invalid:1080', 'Edited'),
        _ => Future<void>.value(),
      };
      var allowed = true;
      final choice = client.selectAutomatic(
        source,
        target,
        allowed: () => allowed,
      );
      if (scenario == 'connect') client.state = 'running';
      if (scenario == 'refresh') allowed = false;
      directory.release.complete();
      await write;
      await edit;
      expect(await choice, scenario == 'valid');
      expect(client.selected, scenario == 'valid' ? 1 : 0);
    });
  }
}
