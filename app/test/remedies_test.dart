import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pitocore/core/app_state.dart';
import 'package:pitocore/core/live.dart';
import 'package:pitocore/main.dart';
import 'package:pitocore/screens/remedies.dart';
import 'package:pitocore/ui/glass.dart';
import 'package:pitocore/ui/nav.dart';

import 'fakes.dart';

void main() {
  test(
    'automatic fixes migrate once, tell one story and keep the chosen setting',
    () {
      final book = NotificationBook({}, {
        'choices': [],
        'open': <String, dynamic>{},
        'cursor': 1,
      });
      expect(book.choices, contains('remedies'));
      final row = {
        'kind': 'remedy_container',
        'id': 2,
        'level': 'info',
        'target': 'docker:local:web',
        'since': 2,
        'ended': 2,
        'data': {
          'fault': 'container_stopped',
          'attempt': 1,
          'result': 'running',
          'alert': 1,
        },
      };
      final item = book
          .apply(machine, [], [row], muted: false, complete: true, now: 3)
          .single;
      expect(item['title'], 'web stopped. Started again, running.');
      expect(item['place'], 'docker:local:web');
      expect(
        serverAlert({
          ...row,
          'data': {'result': 'manual'},
        }, machine).title,
        'web was stopped on purpose.',
      );
      expect(
        Alert.fromJson(serverAlert(row, machine).toJson()).fixed,
        'alert:1',
      );
      book.choices.remove('remedies');
      expect(
        NotificationBook({}, book.toJson()).choices,
        isNot(contains('remedies')),
      );
    },
  );

  Future<FakeApi> open(WidgetTester tester, {bool viewer = false}) async {
    final device = FakeDevice(), api = FakeApi(machine, device);
    if (viewer) api.permissions.value = {'view'};
    api.answers['/remedies'] = {
      'disk': {
        'limit': 85,
        'enabled': false,
        'trash': false,
        'build_cache': false,
        'dangling_images': false,
        'unknown': [],
      },
      'containers': [
        if (!viewer)
          {'id': 'docker:other:db', 'enabled': false, 'can_control': true},
        {'id': 'docker:local:web', 'enabled': true, 'missing': true},
      ],
    };
    api.answers['/remedies/disk/preview'] = {
      'trash': {'count': 1, 'bytes': 512},
      'sources': [
        for (final name in ['local', 'other'])
          {
            'name': name,
            'known': name == 'local',
            'build_cache': 1024,
            'dangling_images': {'count': 2, 'bytes': 2048},
          },
      ],
    };
    final app = AppState(device, NoFile(), '', connect: (_, _) => api)
      ..machines.add(machine);
    app.prefs.motion = 0;
    final nav = Nav();
    addTearDown(() async {
      await tester.pumpWidget(const SizedBox());
      app.dispose();
      nav.dispose();
    });
    await tester.pumpWidget(PitoApp(app, nav: nav));
    await tester.pumpAndSettle();
    remedies(
      tester.element(find.byType(Text).first),
      api,
      focus: 'docker:local:web',
    );
    await tester.pumpAndSettle();
    return api;
  }

  testWidgets('alert target first and cleanup choices with inline estimates', (
    tester,
  ) async {
    final api = await open(tester);
    SwitchItem choice(String title) =>
        tester.widget<SwitchItem>(find.widgetWithText(SwitchItem, title));
    Future<void> toggle(String title) async {
      final row = choice(title);
      row.onChange!(!row.on);
      await tester.pumpAndSettle();
    }

    expect(
      tester.widgetList<SwitchItem>(find.byType(SwitchItem)).first.title,
      'web',
    );
    expect(choice('web').detail, startsWith('local'));
    expect(choice('db').detail, 'other');
    expect(find.text('Build cache'), findsNothing);
    expect(find.text('Disk limit 85%'), findsNothing);
    expect(api.calls.where((c) => c.$2.endsWith('/preview')), isEmpty);
    await toggle('Clean automatically');
    expect(choice('Build cache').on, isTrue);
    expect(choice('Build cache').detail, contains('1 KB'));
    expect(choice('Untagged images').on, isTrue);
    expect(choice('Untagged images').detail, contains('2 KB'));
    expect(choice('Files in the trash').on, isFalse);
    expect(choice('Files in the trash').detail, contains('512 B'));
    const permission = 'Allow cleanup when the Docker disk is unknown';
    expect(choice(permission).detail, contains('other'));
    await toggle(permission);
    expect(choice('Build cache').detail, contains('2 KB'));
    await toggle('Build cache');
    await toggle('Untagged images');
    expect(
      tester.widget<Act>(find.widgetWithText(Act, 'Save disk rule')).onTap,
      isNull,
    );
    await toggle('Clean automatically');
    expect(find.text('Files in the trash'), findsNothing);
  });

  testWidgets('viewers cannot change a rule or run a preview', (tester) async {
    final api = await open(tester, viewer: true);
    expect(find.text('web'), findsOneWidget);
    expect(find.text('Missing. Turn off to remove this rule.'), findsOneWidget);
    expect(
      tester
          .widgetList<SwitchItem>(find.byType(SwitchItem))
          .every((item) => item.onChange == null),
      isTrue,
    );
    expect(
      api.calls.where((c) => c.$2.endsWith('/preview') || c.$1 == 'PUT'),
      isEmpty,
    );
  });
}
