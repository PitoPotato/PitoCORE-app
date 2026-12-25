import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:pitocore/core/api.dart';
import 'package:pitocore/screens/first_steps.dart';
import 'package:pitocore/ui/nav.dart';

import 'fakes.dart';
import 'screens_test.dart' show show, settle, finish, loadScreenFonts;

void main() {
  setUpAll(loadScreenFonts);
  testWidgets('the checklist reflects machine answers and can be dismissed', (tester) async {
    final (app, _) = await show(
      tester,
      const Size(1280, 840),
      (_) {},
      prepare: (api) {
        (api.answers['/machine'] as Json)['core'] = {
          'version': 'test',
          'platform': 'linux',
          'features': ['codex_chat', 'alert_settings', 'backups'],
        };
        api.answers['/codex'] = {'installed': true, 'signed_in': false};
        api.answers['/backups'] = {
          'available': true,
          'plans': [
            {'name': 'existing'},
          ],
        };
        api.answers['/alerts/settings'] = {'cpu': 90, 'ram': 90, 'disk': 90, 'temperature': 85, 'minutes': 5};
      },
    );
    final list = find.byType(SetupList);
    await tester.ensureVisible(list);
    await settle(tester);
    expect(find.descendant(of: list, matching: find.text('Codex')), findsOneWidget);
    expect(find.descendant(of: list, matching: find.text('Backups')), findsNothing);
    expect(find.text('Review default thresholds'), findsOneWidget);
    await tester.tap(find.bySemanticsLabel('Hide this section'));
    await settle(tester);
    expect(app.prefs.tips, isFalse);
    expect(find.byType(SetupList), findsNothing);
    await finish(tester, app);
  });
  testWidgets('welcome guide can be skipped and starts a tour after the first pairing', (tester) async {
    final (state, nav) = await show(tester, const Size(390, 844), (_) {}, paired: false);
    expect(find.text('Welcome to PitoCORE'), findsOneWidget);
    await tester.tap(find.text('First steps'));
    await settle(tester);
    await tester.tap(find.text('Next'));
    await settle(tester);
    expect(find.text('Installation guide'), findsOneWidget);
    await tester.tap(find.text('Skip'));
    await settle(tester);
    expect(state.machines, isEmpty);
    await state.add(machine);
    await settle(tester);
    await settle(tester);
    expect(find.byType(TourMark), findsOneWidget);
    await tester.tap(find.text('Next'));
    await settle(tester);
    expect(nav.section, Section.overview);
    await tester.tap(find.text('Skip'));
    await settle(tester);
    expect(find.byType(TourMark), findsNothing);
    await finish(tester, state);
  });

  testWidgets('existing machine skips the tour and Settings can replay only available pages', (tester) async {
    final (state, nav) = await show(
      tester,
      const Size(1280, 840),
      (n) => n.section = Section.settings,
      prepare: (api) {
        (api.answers['/machine'] as Json)['core'] = {'version': 'old', 'platform': 'windows', 'features': []};
        api.permissions.value = {'view'};
      },
    );
    expect(find.byType(TourMark), findsNothing);
    await tester.tap(find.text('Take the tour'));
    await settle(tester);
    expect(nav.tour, [Section.main, Section.overview, Section.alerts]);
    await tester.tap(find.text('Next'));
    await settle(tester);
    await tester.tap(find.text('Next'));
    await settle(tester);
    expect(nav.section, Section.alerts);
    await tester.tap(find.text('Finish'));
    await settle(tester);
    expect(nav.tour, isEmpty);
    await finish(tester, state);
  });
}
