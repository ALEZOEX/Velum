import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:velum/client.dart';
import 'package:velum/process_picker.dart';
import 'package:velum/route_dialogs.dart';
import 'package:velum/route_rules.dart';

class _WindowsClient extends VelumClient {
  _WindowsClient() : super(directory: Directory('unused'));
  @override
  bool get usesWindowsService => true;
}

void main() {
  const path = r'C:\Program Files\Epic Games\EpicGamesLauncher.EXE';
  const name = 'EpicGamesLauncher.EXE';
  test('Windows uses a literal case-sensitive basename only', () {
    expect(windowsProcessName(path), name);
    expect(windowsProcessName('D:/Пример/Моя игра.exe'), 'Моя игра.exe');
    for (final bad in [
      'game.exe',
      r'C:game.exe',
      r'\\server\share\game.exe',
      r'\\?\C:\game.exe',
      r'C:\..\game.exe',
      r'C:\a.exe:game.exe',
      r'C:\a.exe\',
      r'C:\.exe',
      r'C:\NUL.exe',
      r'C:\ game.exe',
      r'C:\game.exe.lnk',
      r'C:\game.exe --run',
      r'C:\*.exe',
      'C:/game\u202e.exe',
    ]) {
      expect(() => windowsProcessName(bad), throwsFormatException, reason: bad);
    }
    for (final bad in [path, '/tmp/game.exe', 'game', 'game.exe ', 'x?.exe']) {
      expect(() => validateWindowsProcessName(bad), throwsFormatException);
    }
  });

  test('Linux resolves a link to a regular executable and rejects invalid files', () async {
    final dir = await Directory.systemTemp.createTemp('velum-process-');
    addTearDown(() => dir.delete(recursive: true));
    final binary = File(Platform.resolvedExecutable);
    final link = await Link('${dir.path}/launcher').create(binary.path);
    expect(
      await linuxProcessPath(link.path),
      await binary.resolveSymbolicLinks(),
    );
    final data = await File('${dir.path}/data').writeAsString('not executable');
    for (final bad in [
      'game',
      '//bin/sh',
      '/dev/null',
      '/proc/self/exe',
      dir.path,
      data.path,
    ]) {
      await expectLater(linuxProcessPath(bad), throwsFormatException);
    }
    await link.delete();
    await expectLater(linuxProcessPath(link.path), throwsFormatException);
    // Copy the execute bits in the test directory only. Never invoke the file.
    final script = await File('/bin/true').copy('${dir.path}/script');
    final handle = await script.open(mode: FileMode.append);
    try {
      await handle.truncate(18);
    } finally {
      await handle.close();
    }
    await expectLater(linuxProcessPath(script.path), throwsFormatException);
    await script.writeAsString('#!/bin/sh\nexit 1\n');
    expect((await script.stat()).mode & 0x49, isNonZero);
    await expectLater(linuxProcessPath(script.path), throwsFormatException);
  }, skip: !Platform.isLinux);

  RouteRule? saved;
  const choose = 'Выбрать приложение';
  const process = ValueKey('Процесс');
  Future<void> mount(
    WidgetTester tester,
    Future<String?> Function() select, {
    bool domain = false,
    String existingName = 'old.exe',
  }) async {
    saved = null;
    final client = _WindowsClient();
    addTearDown(client.dispose);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (context) => TextButton(
              onPressed: () async {
                saved = await editRouteRule(
                  context,
                  client,
                  existing: domain
                      ? null
                      : {
                          'type': 'process',
                          'value': existingName,
                          'action': 'block',
                        },
                  chooseFile: ({required bool windows}) {
                    expect(windows, isTrue);
                    return select();
                  },
                );
              },
              child: const Text('Open'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('Open'));
    await tester.pumpAndSettle();
  }

  Future<void> tap(WidgetTester tester, String label) async {
    final target = find.text(label).last;
    await tester.ensureVisible(target);
    await tester.pumpAndSettle();
    await tester.tap(target);
    await tester.pumpAndSettle();
  }

  testWidgets('selection replaces the visible field and preserves the action', (
    tester,
  ) async {
    await mount(tester, () async => path);
    expect(find.textContaining('с тем же именем'), findsOneWidget);
    await tap(tester, choose);
    expect(find.text(name), findsOneWidget);
    expect(find.text('old.exe'), findsNothing);
    expect(find.text(path), findsNothing);
    expect(saved, isNull);
    await tap(tester, 'Сохранить');
    expect(saved, {'type': 'process', 'value': name, 'action': 'block'});
  });

  testWidgets(
    'cancel and plugin failure preserve manual edits without disclosing paths',
    (tester) async {
      var count = 0;
      await mount(tester, () async {
        if (++count == 1) return null;
        throw FileSystemException('private', path);
      });
      await tester.enterText(find.byKey(process), 'typed.exe');
      await tap(tester, choose);
      expect(find.text('typed.exe'), findsOneWidget);
      expect(find.textContaining('Не удалось'), findsNothing);
      await tap(tester, choose);
      expect(find.textContaining('Не удалось'), findsOneWidget);
      expect(find.textContaining('private'), findsNothing);
      expect(find.text('typed.exe'), findsOneWidget);
      await tester.enterText(find.byKey(process), 'wrong.bat');
      await tap(tester, 'Сохранить');
      expect(saved, isNull);
      expect(find.textContaining('без пути'), findsOneWidget);
    },
  );

  testWidgets('manual launcher and helper list requires separate rules', (
    tester,
  ) async {
    await mount(tester, () async => null);
    for (final separator in [', ', ' ']) {
      await tester.enterText(
        find.byKey(process),
        '$name${separator}EpicWebHelper.exe',
      );
      await tap(tester, 'Сохранить');
      expect(saved, isNull);
      expect(find.textContaining('Введите одно имя'), findsOneWidget);
    }
    await tester.enterText(find.byKey(process), 'EpicWebHelper.exe');
    await tap(tester, 'Сохранить');
    expect(saved?['value'], 'EpicWebHelper.exe');
  });

  testWidgets('a selected literal filename may contain a comma', (
    tester,
  ) async {
    await mount(tester, () async => r'C:\Games\One.exe, Two.exe');
    await tap(tester, choose);
    await tap(tester, 'Сохранить');
    expect(saved?['value'], 'One.exe, Two.exe');
  });

  testWidgets('reopening a saved literal does not require the file again', (
    tester,
  ) async {
    const literal = 'One.exe, Two.exe';
    await mount(tester, () async => null, existingName: literal);
    await tap(tester, 'Сохранить');
    expect(saved?['value'], literal);
  });

  testWidgets('a late selection cannot replace a newer manual edit', (
    tester,
  ) async {
    final pending = Completer<String?>();
    await mount(tester, () => pending.future);
    await tap(tester, choose);
    await tester.enterText(find.byKey(process), 'new.exe');
    await tap(tester, 'Сохранить');
    expect(saved, isNull);
    pending.complete(path);
    await tester.pumpAndSettle();
    expect(find.text('new.exe'), findsOneWidget);
    await tap(tester, 'Сохранить');
    expect(saved?['value'], 'new.exe');
  });

  testWidgets(
    'picker only appears for processes and ignores results after dismissal',
    (tester) async {
      final pending = Completer<String?>();
      await mount(tester, () => pending.future, domain: true);
      expect(find.text(choose), findsNothing);
      await tester.tap(find.byType(DropdownButtonFormField<String>).first);
      await tester.pumpAndSettle();
      await tap(tester, routeTypes['process']!);
      await tap(tester, choose);
      await tap(tester, 'Отмена');
      pending.complete(path);
      await tester.pumpAndSettle();
      expect(saved, isNull);
      expect(tester.takeException(), isNull);
    },
  );
}
