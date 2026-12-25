import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pitocore/core/api.dart';
import 'package:pitocore/core/live.dart';
import 'package:pitocore/ui/nav.dart';

import 'fakes.dart' show machine;
import 'screens_test.dart' show show, settle, finish, api;

void main() {
  test('a unit alert keeps its service and time when saved', () {
    final alert = serverAlert({
      'id': '42', 'since': 1234, 'kind': 'failed', 'target': 'systemd:user:example.service',
    }, machine);
    final restored = Alert.fromJson(alert.toJson());
    expect(restored.place, 'systemd:user:example.service');
    expect(restored.at.millisecondsSinceEpoch, 1234000);
  });

  testWidgets('logs select services and build only visible lines on a phone', (tester) async {
    final (app, _) = await show(
      tester,
      const Size(390, 844),
      (n) => n.section = Section.system,
      prepare: (api) {
        (api.answers['/machine'] as Json)['core'] = {
          'version': 'test',
          'platform': 'linux',
          'features': ['logs'],
        };
        api.answers['/logs'] = {
          'rows': [
            for (var i = 0; i < 5000; i++)
              {'id': 'docker:rootless:webshop-web', 'time': 10000 + i, 'text': 'Line $i', 'level': 'other'},
          ],
          'errors': {},
          'cut': true,
          'dropped': 4,
        };
      },
    );
    app.saveLogServices(api.machine.id, {'docker:rootless:webshop-web'});
    await tester.tap(find.text('Logs'));
    await settle(tester);
    await settle(tester);
    expect(find.text('Line 4999'), findsOneWidget);
    expect(find.text('Line 1'), findsNothing);
    expect(find.textContaining('+4'), findsOneWidget);
    final messages = <MethodCall>[];
    for (final channel in [SystemChannels.platform, const MethodChannel('pitocore/device')]) {
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (call) async {
        messages.add(call);
        return null;
      });
    }
    for (final action in ['Copy', 'Share']) {
      await tester.tap(find.bySemanticsLabel('Copy or share logs'));
      await settle(tester);
      expect(find.text('filtered excerpt'), findsOneWidget);
      expect(api.calls.lastWhere((c) => c.$2 == '/logs/redact').$3, contains('Line 4999'));
      await tester.tap(find.text(action));
      await settle(tester);
      final call = messages.singleWhere(
        (c) => c.method == (action == 'Copy' ? 'Clipboard.setData' : 'shareText'),
      );
      expect(call.arguments['text'], 'filtered excerpt');
    }
    await finish(tester, app);
  });
}
