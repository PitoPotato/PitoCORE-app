import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pitocore/core/api.dart';
import 'package:pitocore/core/app_state.dart';
import 'package:pitocore/main.dart';
import 'package:pitocore/screens/updates.dart';
import 'package:pitocore/ui/glass.dart';
import 'package:pitocore/ui/nav.dart';

import 'fakes.dart';

void main() {
  testWidgets(
    'Container switches preserve unlisted ignores and update status shows its date',
    (tester) async {
      tester.view
        ..physicalSize = const Size(1280, 1000)
        ..devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final device = FakeDevice(), nav = Nav()..section = Section.settings;
      final api = FakeApi(machine, device);
      final state = AppState(device, NoFile(), '', connect: (_, _) => api)
        ..machines.add(machine);
      state.prefs.motion = 0;
      const absent = 'docker:fixture:absent';
      final instance = 'a' * 64;
      Json container(String name) => {
        'id': 'docker:fixture:$name',
        'instance': name == 'existing' ? instance : 'b' * 64,
        'name': name,
        'source': 'fixture',
        'kind': 'docker',
        'ok': true,
      };
      (api.answers['/machine'] as Json)['core'] = {
        'version': '0.3.0',
        'platform': 'linux',
        'features': ['alert_settings', 'updates'],
      };
      api.answers['/services'] = {
        'services': [container('existing'), container('newly-ignored')],
        'errors': [],
      };
      api.answers['/alerts/settings'] = {
        'disk': 90,
        'cpu': 90,
        'ram': 90,
        'temperature': 85,
        'minutes': 5,
        'ignore': [instance, absent],
      };
      api.answers['/updates'] = {
        'core': {
          'state': 'done',
          'finished': DateTime(2026, 12, 24, 12).millisecondsSinceEpoch / 1000,
        },
      };
      nav.settings = 2;
      addTearDown(() async {
        await tester.pumpWidget(const SizedBox());
        state.dispose();
        nav.dispose();
      });

      await tester.pumpWidget(PitoApp(state, nav: nav));
      await tester.pumpAndSettle();
      await tester.tap(find.text(machine.name).last);
      await tester.pumpAndSettle();
      final old = find.widgetWithText(SwitchItem, 'existing');
      final next = find.widgetWithText(SwitchItem, 'newly-ignored');
      expect(tester.widget<SwitchItem>(old).on, isTrue);
      expect(tester.widget<SwitchItem>(next).on, isFalse);
      await tester.ensureVisible(old);
      await tester.tap(old);
      await tester.ensureVisible(next);
      await tester.tap(next);
      await tester.ensureVisible(find.text('Lưu'));
      await tester.tap(find.text('Lưu'));
      await tester.pumpAndSettle();
      final sent =
          api.calls
                  .singleWhere(
                    (call) => call.$1 == 'PUT' && call.$2 == '/alerts/settings',
                  )
                  .$3
              as Json;
      expect(sent['ignore'], [absent, 'docker:fixture:newly-ignored']);

      await nav.go(() => nav.settings = updatesPart);
      await tester.pumpAndSettle();
      expect(find.text('Đã cập nhật ngày 24/12/2026'), findsOneWidget);
    },
  );
}
