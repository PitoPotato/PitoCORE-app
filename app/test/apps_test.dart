import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:pitocore/core/api.dart';
import 'package:pitocore/ui/nav.dart';

import 'screens_test.dart' show show, settle, finish, api;

void main() {
  testWidgets('installation defaults to loopback and requires confirmation', (tester) async {
    final (app, _) = await show(
      tester,
      const Size(390, 844),
      (n) => n.section = Section.docker,
      prepare: (api) {
        (api.answers['/machine'] as Json)['core'] = {
          'version': 'test',
          'platform': 'linux',
          'features': ['docker', 'apps'],
        };
        api.answers['/apps'] = {
          'apps': [
            {
              'id': 'uptime-kuma',
              'name': 'Uptime Kuma',
              'memory_mb': 512,
              'disk_mb': 1024,
              'port': 3001,
              'fields': ['name', 'folder', 'timezone', 'port', 'network'],
              'installed': [],
            },
          ],
        };
      },
    );
    await tester.tap(find.bySemanticsLabel('Create new'));
    await settle(tester);
    for (final name in ['Docker apps', 'Install']) {
      await tester.tap(find.text(name));
      await settle(tester);
    }
    expect(find.text('This machine only'), findsOneWidget);
    expect(find.textContaining('ufw'), findsOneWidget);
    final inputs = find.byType(TextField);
    await tester.enterText(inputs.at(inputs.evaluate().length - 3), '/demo/monitor');
    await tester.pump();
    await tester.ensureVisible(find.text('Install').last);
    await tester.tap(find.text('Install').last);
    await settle(tester);
    expect(find.textContaining('uptime-kuma\n/demo/monitor'), findsOneWidget);
    expect(api.calls.any((c) => c.$1 == 'POST'), isFalse);
    await finish(tester, app);
  });
}
