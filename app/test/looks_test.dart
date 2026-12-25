import 'dart:convert';

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pitocore/core/app_state.dart';
import 'package:pitocore/ui/details.dart';
import 'package:pitocore/ui/layouts.dart';
import 'package:pitocore/ui/look.dart';
import 'package:pitocore/ui/nav.dart';

import 'screens_test.dart' show finish, loadScreenFonts, places, settle, show;

const _phone = Size(390, 844), _wide = Size(1280, 800);

/// The pages that a choice for a part changes.
const _pages = {
  Part.main: ['main'],
  Part.overview: ['overview'],
  Part.docker: ['docker', 'container'],
  Part.side: ['main', 'overview'],
  Part.files: ['files', 'editor'],
  Part.terminal: ['sessions', 'terminal'],
  Part.ai: ['ai'],
  Part.alerts: ['alerts'],
  Part.system: ['system'],
};

void main() {
  setUpAll(loadScreenFonts);

  // An overflow or an exception fails these by itself.
  for (final style in Style.values) {
    testWidgets('every page fits in the style ${style.name}', (tester) async {
      for (final size in [_phone, _wide]) {
        final (state, nav) = await show(tester, size, (_) {});
        state.setPrefs((p) => p.style = style.name);
        for (final place in places.values) {
          nav.go(() {
            nav
              ..service = null
              ..file = null
              ..session = null
              ..history = false;
            place(nav);
          });
          await settle(tester);
        }
        await finish(tester, state);
      }
    });

    for (final part in Part.values) {
      testWidgets('every layout of ${part.name} fits in the style ${style.name}', (tester) async {
        final bad = <String>[];
        for (final (size, text, locale) in [
          (const Size(340, 640), 1.0, 'en'),
          (_phone, 1.0, 'de'),
          (_phone, 1.3, 'en'),
          (const Size(900, 640), 1.0, 'de'),
          (_wide, 1.0, 'ar'),
          (_wide, 1.3, 'en'),
        ]) {
          if (part.big && size.width < 900) continue;
          for (final page in _pages[part]!) {
            final (state, _) = await show(tester, size, places[page]!, text: text, locale: locale);
            if (tester.takeException() case final problem?) bad.add('$page default $size $text $locale: $problem');
            for (final layout in part.layouts) {
              state.setPrefs((p) => p
                ..style = style.name
                ..layouts[part.name] = layout.name);
              await settle(tester);
              final problem = tester.takeException();
              if (problem != null) bad.add('$page ${layout.name} $size $text $locale: ${'$problem'.split('\n').first}');
            }
            await finish(tester, state);
          }
        }
        expect(bad, isEmpty);
      });
    }
  }

  // Every choice about readings in every layout they stand in, then the choices about surfaces.
  for (final (part, details) in [
    (Part.main, Detail.values.where((d) => d.name.startsWith('home') || d == Detail.past)),
    (Part.overview, Detail.values.where((d) => d.name.startsWith('overview') || d == Detail.past)),
    (Part.docker, [Detail.icons, Detail.corners, Detail.density, Detail.ground, Detail.glow]),
  ]) {
    for (final layout in part.layouts) {
      testWidgets('every detail fits in ${part.name} ${layout.name}', (tester) async {
        final bad = <String>[];
        for (final (size, text, locale) in [
          (const Size(340, 640), 1.0, 'de'),
          (_phone, 1.3, 'en'),
          (const Size(900, 640), 1.0, 'de'),
          (_wide, 1.3, 'ar'),
        ]) {
          for (final page in _pages[part]!) {
            final (state, _) = await show(tester, size, places[page]!, text: text, locale: locale);
            for (final style in [Style.water, Style.plain]) {
              for (final detail in details) {
                for (final kind in detail.choices) {
                  state.setPrefs((p) => p
                    ..style = style.name
                    ..layouts[part.name] = layout.name
                    ..details = {detail.name: kind.name});
                  await settle(tester);
                  final problem = tester.takeException();
                  if (problem != null) {
                    bad.add('$page ${style.name} ${detail.name} ${kind.name} $size $text $locale: ${'$problem'.split('\n').first}');
                  }
                }
              }
            }
            await finish(tester, state);
          }
        }
        expect(bad, isEmpty);
      });
    }
  }

  testWidgets('the layouts show the same readings and lead to the same places', (tester) async {
    for (final size in [_phone, _wide]) {
      for (final layout in Part.main.layouts) {
        final (state, nav) = await show(tester, size, (_) {});
        state.setPrefs((p) => p.layouts['main'] = layout.name);
        await settle(tester);
        expect(find.text('CPU'), findsWidgets, reason: layout.name);
        // The side bar has the name of the machine as well.
        await tester.tap(find.text('homeserver').at(size == _wide ? 1 : 0));
        await settle(tester);
        expect(nav.section, Section.overview, reason: layout.name);
        await finish(tester, state);
      }
    }
  });

  testWidgets('a container opens and closes in the layouts without a fixed half', (tester) async {
    for (final layout in [Layout.grid, Layout.bars]) {
      final (state, nav) = await show(tester, _wide, places['docker']!);
      state.setPrefs((p) => p.layouts['docker'] = layout.name);
      await settle(tester);
      expect(find.text('Select a container to view logs, control it, and change settings.'), findsNothing);
      await tester.tap(find.text('webshop-web'));
      await settle(tester);
      expect(nav.service, 'docker:rootless:webshop-web');
      await tester.tap(find.bySemanticsLabel('Close'));
      await settle(tester);
      expect(nav.service, isNull);
      await finish(tester, state);
    }
  });

  testWidgets('a new installation chooses a style and the layouts step by step', (tester) async {
    for (final size in [_phone, _wide]) {
      final (state, _) = await show(tester, size, (_) {});
      state.setPrefs((p) => p.looked = false);
      await settle(tester);
      expect(find.text('Choose a style'), findsOneWidget);
      expect(find.text('homeserver'), findsNothing);
      await tester.tap(find.text('Color tiles'));
      await settle(tester);
      expect(state.prefs.style, 'tiles');
      final parts = Part.on(wide: size == _wide);
      for (final part in parts) {
        await tester.tap(find.text('Next'));
        await settle(tester);
        expect(find.text('Choose a layout for ${part.title}'), findsOneWidget);
      }
      await tester.tap(find.text('Back'));
      await settle(tester);
      final last = parts[parts.length - 2], pick = last.layouts.last;
      await tester.tap(find.text(pick.title));
      await settle(tester);
      expect(state.prefs.layouts, {last.name: pick.name});
      // The layout of the style itself is no choice of its own.
      await tester.tap(find.text(last.defaults[Style.tiles.index].title));
      await settle(tester);
      expect(state.prefs.layouts, isEmpty);
      await tester.tap(find.text('Next'));
      await settle(tester);
      await tester.tap(find.text('Done'));
      await settle(tester);
      expect(state.prefs.looked, isTrue);
      expect(find.text('homeserver'), findsWidgets);
      await finish(tester, state);
    }
  });

  testWidgets('the chooser can be skipped and fits every size and language', (tester) async {
    for (final (size, text, locale) in [
      (const Size(340, 640), 1.3, 'de'),
      (_phone, 1.3, 'hi'),
      (const Size(900, 640), 1.3, 'ru'),
      (_wide, 1.0, 'ar'),
    ]) {
      final (state, _) = await show(tester, size, (_) {}, text: text, locale: locale);
      state.setPrefs((p) => p
        ..looked = false
        ..layouts['ai'] = 'rows');
      await settle(tester);
      await finish(tester, state);
    }
    final (state, _) = await show(tester, _wide, (_) {});
    state.setPrefs((p) => p
      ..looked = false
      ..layouts['ai'] = 'rows');
    await settle(tester);
    await tester.tap(find.text('Use the defaults'));
    await settle(tester);
    expect(state.prefs.looked, isTrue);
    expect(state.prefs.layouts, isEmpty);
    await finish(tester, state);
  });

  testWidgets('the settings change the look at once and go back to the defaults', (tester) async {
    final (state, _) = await show(tester, _wide, places['settings-looks']!);
    await tester.tap(find.text('Minimal'));
    await settle(tester);
    expect(state.prefs.style, 'plain');
    state.setPrefs((p) => p.layouts['side'] = 'dock');
    await settle(tester);
    final back = find.text('Back to the layouts of “Minimal”');
    await tester.scrollUntilVisible(back, 400, scrollable: find.byType(Scrollable).last);
    await settle(tester);
    await tester.tap(back);
    await settle(tester);
    expect(state.prefs.layouts, isEmpty);
    await tester.ensureVisible(find.text('Choose step by step again'));
    await settle(tester);
    await tester.tap(find.text('Choose step by step again'));
    await settle(tester);
    expect(find.text('Choose a style'), findsOneWidget);
    await finish(tester, state);
  });

  testWidgets('fine-tuning changes one detail and goes back to those of the style', (tester) async {
    for (final (size, locale) in [(_wide, 'en'), (const Size(340, 640), 'en')]) {
      final (state, _) = await show(tester, size, (n) => n
        ..section = Section.settings
        ..settings = 1, locale: locale);
      final list = find.byType(Scrollable).last;
      await tester.tap(find.text('Fine-tuning'));
      await settle(tester);
      Future<void> tap(Finder what) async {
        await tester.scrollUntilVisible(what, 200, scrollable: list);
        await tester.ensureVisible(what);
        await settle(tester);
        await tester.tap(what);
        await settle(tester);
      }

      await tap(find.bySemanticsLabel('Readings: Column').first);
      expect(state.prefs.details, {'homeReadings': 'columns'});
      // What the style does anyway is not kept, so that it follows a later change of style.
      await tap(find.bySemanticsLabel('Readings: Water orb').first);
      expect(state.prefs.details, isEmpty);
      await tap(find.text('CPU over the past 24 hours'));
      expect(state.prefs.details, {'homeChart': 'on'});
      await tap(find.bySemanticsLabel('Corners: Square'));
      expect(state.prefs.details, {'homeChart': 'on', 'corners': 'square'});
      await tap(find.text('Back to the details of “Water glass”'));
      expect(state.prefs.details, isEmpty);
      await finish(tester, state);
    }
  });

  test('the look is kept, and an older file is asked once', () {
    final prefs = Prefs();
    expect(prefs.looked, isTrue);
    prefs.read({'compact': false});
    expect((prefs.style, prefs.looked, Part.side.of(prefs)), ('water', false, Layout.names));
    prefs
      ..style = 'sheet'
      ..looked = true
      ..layouts = {'files': 'grid', 'docker': 'gone'}
      ..details = {'corners': 'square', 'homeReadings': 'gone', 'icons': 'rings'};
    final again = Prefs()..read(jsonDecode(jsonEncode(prefs.toJson())) as Map<String, dynamic>);
    expect((again.style, again.looked), ('sheet', true));
    expect(Part.files.of(again), Layout.grid);
    // A layout that a later version no longer has falls back to the style.
    expect(Part.docker.of(again), Layout.bars);
    expect(Detail.corners.of(again), Kind.square);
    expect((Detail.homeReadings.of(again), Detail.icons.of(again)), (Kind.bars, Kind.disc));
  });
}
