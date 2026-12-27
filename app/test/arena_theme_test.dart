import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:velum/arena_settings.dart';
import 'package:velum/arena_style.dart';
import 'package:velum/client.dart';
import 'package:velum/main.dart';
import 'package:velum/mobile.dart';

class _Client extends VelumClient {
  @override
  Future<void> saveSettings(Map<String, dynamic> value) async {
    settings = {...settings, ...value};
    notifyListeners();
  }
}

void main() {
  test('light palettes keep readable accents and text', () {
    final accents = <Color>{};
    for (final (id, _, _, _) in ArenaSettings.palettes) {
      final colors = arenaTheme(Brightness.light, themeId: id).colorScheme;
      accents.add(colors.primary);
      for (final surface in [
        colors.surface,
        colors.panel,
        colors.surfaceContainerLow,
      ]) {
        for (final ink in [
          colors.primary,
          colors.secondary,
          colors.onSurface,
          colors.onSurfaceVariant,
          colors.warningInk,
        ]) {
          final ratio =
              (surface.computeLuminance() + .05) /
              (ink.computeLuminance() + .05);
          expect(
            ratio,
            greaterThanOrEqualTo(4.5),
            reason: '$id $ink on $surface',
          );
        }
      }
    }
    expect(accents.length, ArenaSettings.palettes.length);
  });
  for (final mobile in [false, true]) {
    testWidgets(
      'theme follows the selected mode on ${mobile ? 'Android' : 'desktop'}',
      (tester) async {
        final client = _Client();
        addTearDown(client.dispose);
        final platform = tester.binding.platformDispatcher;
        addTearDown(platform.clearPlatformBrightnessTestValue);
        platform.platformBrightnessTestValue = Brightness.light;
        await tester.pumpWidget(
          mobile
              ? MobileApp(client: client)
              : VelumApp(client: client, initialize: false),
        );
        Brightness brightness() =>
            Theme.of(tester.element(find.byType(ArenaBackdrop))).brightness;
        expect(brightness(), Brightness.dark);
        Future<void> tap(Finder target) async {
          await tester.ensureVisible(target);
          await tester.pumpAndSettle();
          await tester.tap(target);
          await tester.pumpAndSettle();
        }

        await tap(
          mobile ? find.text('Настройки') : find.byKey(const ValueKey('nav-5')),
        );
        if (!mobile) await tap(find.text('Тема оформления'));
        Future<void> select(String selected, String next) async {
          await tap(mobile ? find.text('Режим темы') : find.text(selected));
          await tap(find.text(next).last);
        }

        await select('Тёмная', 'Светлая');
        expect(client.settings['theme'], 'light');
        expect(brightness(), Brightness.light);
        platform.platformBrightnessTestValue = Brightness.dark;
        await tester.pumpAndSettle();
        expect(brightness(), Brightness.light);
        await select('Светлая', 'Системная');
        expect(client.settings['theme'], 'system');
        expect(brightness(), Brightness.dark);
        platform.platformBrightnessTestValue = Brightness.light;
        await tester.pumpAndSettle();
        expect(brightness(), Brightness.light);
        await select('Системная', 'Тёмная');
        expect(client.settings['theme'], 'dark');
        expect(brightness(), Brightness.dark);
      },
    );
  }
}
