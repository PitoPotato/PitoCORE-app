import 'dart:convert';
import 'dart:io';

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart' show Slider;
import 'package:pitocore/core/api.dart';
import 'package:pitocore/core/app_state.dart';
import 'package:pitocore/core/live.dart';
import 'package:pitocore/main.dart';
import 'package:pitocore/screens/home.dart';
import 'package:pitocore/screens/notices.dart';
import 'package:pitocore/ui/glass.dart';
import 'package:pitocore/ui/nav.dart';

import 'fakes.dart';

class _Local extends FakeDevice {
  _Local(this.folder);
  final Directory folder;
  @override
  Future<({String cache, String dir, String name})> info() async =>
      (cache: folder.path, dir: folder.path, name: 'fixture');
}

class _Phone extends FakeDevice {
  _Phone(this.unrestricted, this.xiaomi);
  final bool unrestricted, xiaomi;
  bool? enabledAtCheck;

  @override
  Future<Json> notificationStatus() async {
    enabledAtCheck = background;
    return {'permission': true, 'unrestricted': unrestricted, 'xiaomi': xiaomi, 'blocked': {}};
  }
}

class _TestApi extends FakeApi {
  _TestApi(super.machine, super.device);

  @override
  Future<dynamic> call(String method, String path, {Map<String, String>? query, Object? body, bool ask = true}) async {
    if (path == '/alerts/test' && method == 'POST') return {'id': 22};
    return super.call(method, path, query: query, body: body, ask: ask);
  }
}

void main() {
  const now = 100000;
  Json row(int id, {String kind = 'cpu', int? ended}) => {
    'id': id,
    'kind': kind,
    'target': 'machine',
    'since': ended ?? now,
    'ended': ended,
    'data': {'value': 95, 'limit': 90},
    'level': ended == null ? 'warning' : 'info',
  };
  NotificationBook book() => NotificationBook(AlertKind.values.toSet());
  List<Json> deliver(NotificationBook log, List<Json> active, List<Json> recent, {bool muted = false}) => log
      .apply(machine, active, recent, muted: muted, complete: true, now: now)
      .where((item) => item['keep'] != true)
      .toList();

  test('first contact, offline incidents, age cutoff and no replay after restart', () {
    final log = book();
    final old = row(1, ended: now - 1);
    expect(deliver(log, [row(2)], [old]).single['title'], 'CPU 95%, limit 90%');
    final recent = [
      row(5, kind: 'test', ended: now),
      row(4, ended: now - 5)..['since'] = now - 15,
      row(3, ended: now - 86401),
      old,
    ];
    expect(deliver(log, [row(2)], recent).map((r) => r['id']), ['alert:5', 'alert:4']);
    final restored = NotificationBook({}, jsonDecode(jsonEncode(log)) as Json);
    expect(deliver(restored, [row(2)], recent), isEmpty);
    expect(deliver(restored, [], [row(2, ended: now), ...recent]).single['title'], contains('back to normal'));
    expect(deliver(restored, [], [row(2, ended: now), ...recent]), isEmpty);
  });

  test('recovery defaults follow legacy resources and faults and preserve an explicit opt-out', () {
    expect(book().choices, contains('recovery'));
    for (final kind in AlertKind.values) {
      final migrated = NotificationBook({kind});
      expect(migrated.choices.contains('recovery'), kind == AlertKind.limit || kind == AlertKind.error);
    }
    expect(NotificationBook({}).choices, isEmpty);
    final log = book()..choices.remove('recovery');
    expect(deliver(log, [row(1)], []), hasLength(1));
    final restored = NotificationBook(AlertKind.values.toSet(), jsonDecode(jsonEncode(log)) as Json);
    expect(restored.choices, isNot(contains('recovery')));
    expect(deliver(restored, [], [row(1, ended: now)]), isEmpty);
  });

  test('muted active alerts, summary, recovery and separate choices', () {
    final log = book(), other = book()..choices.remove('cpu');
    expect(deliver(log, [row(1)], [], muted: true), isEmpty);
    expect(deliver(other, [row(1)], []), isEmpty);
    expect(deliver(log, [row(1)], []), hasLength(1));
    expect(deliver(log, [], [row(1, ended: now)]).single['title'], contains('back to normal'));
    expect(deliver(log, [], [row(1, ended: now)]), isEmpty);
    final many = [for (int i = 2; i < 8; i++) row(i)];
    expect(deliver(log, many, []).single['title'], '6 notifications');
    expect(deliver(log, many, []), isEmpty);
  });

  test('global choices migrate into independent machine settings on disk', () async {
    final dir = await Directory.systemTemp.createTemp('notice-test');
    addTearDown(() => dir.delete(recursive: true));
    final device = _Local(dir);
    final second = Machine.fromJson({...machine.toJson(), 'id': 'b' * 32});
    final state = await AppState.load(device);
    await state.add(machine);
    await state.add(second);
    await state.saved;
    state.dispose();
    final file = File('${dir.path}/app.json');
    final data = jsonDecode(await file.readAsString()) as Json;
    data.remove('notifications');
    data['alert_kinds'] = ['error', 'offline'];
    await file.writeAsString(jsonEncode(data));
    final migrated = await AppState.load(device);
    expect(migrated.noticesFor(machine.id).choices, contains('recovery'));
    expect(migrated.noticesFor(machine.id).choices, isNot(contains('temperature')));
    migrated.chooseNotice(machine, 'changes', false);
    await migrated.saved;
    migrated.dispose();
    final restored = await AppState.load(device);
    expect(restored.noticesFor(machine.id).choices, isNot(contains('changes')));
    expect(restored.noticesFor(second.id).choices, contains('changes'));
    restored.dispose();
  });

  test('old core snapshots have neither event marker nor mute', () async {
    final api = FakeApi(machine, FakeDevice());
    api.answers['/alerts'] = {
      'active': [row(1)],
      'recent': [],
    };
    final live = Live(api, onAlert: (_) {});
    live.receive({
      'type': 'reset',
      'stream': 's',
      'counter': 1,
      'data': {'alerts': api.answers['/alerts']},
    });
    await Future<void>.delayed(Duration.zero);
    expect(live.caughtUp, isTrue);
    expect(live.muteUntil, isNull);
    expect(live.coreAlerts!.single['id'], 1);
    expect(api.calls.map((c) => c.$2), ['/alerts']);
    live.dispose();
  });

  test('event-only stream frames fetch history and acknowledge the matching test once', () async {
    final device = FakeDevice(), api = _TestApi(machine, device);
    final app = AppState(device, NoFile(), '', connect: (_, _) => api)..machines.add(machine);
    app.setActive(false);
    final live = app.liveOf(machine);
    addTearDown(app.dispose);
    final ts = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    final recent = [row(20, kind: 'test', ended: ts)];
    final snapshot = <String, dynamic>{'active': [], 'latest': 20, 'mute_until': null};
    api.answers['/alerts'] = {...snapshot, 'recent': recent};
    live.receive({
      'type': 'reset',
      'stream': 's',
      'counter': 1,
      'data': {'alerts': snapshot},
    });
    await Future<void>.delayed(Duration.zero);
    expect(device.notifications.expand((entry) => entry.$2), isEmpty);
    final result = live.testNotification();
    for (final id in [21, 22, 22]) {
      if (id != snapshot['latest']) recent.insert(0, row(id, kind: 'test', ended: ts));
      snapshot['latest'] = id;
      live.receive({'type': 'alerts', 'data': snapshot});
      await Future<void>.delayed(Duration.zero);
    }
    expect(await result, isTrue);
    expect(device.notifications.expand((entry) => entry.$2).map((item) => item['id']), ['alert:21', 'alert:22']);
  });

  for (final (condition, unrestricted, xiaomi, accept, check) in [
    ('restricted battery', false, false, true, true),
    ('Xiaomi autostart', true, true, true, true),
    ('unrestricted battery', true, false, true, false),
    ('declined', false, true, false, false),
  ]) {
    testWidgets('notification prompt routes to settings only when needed · $condition', (tester) async {
      final device = _Phone(unrestricted, xiaomi);
      final app = AppState(device, NoFile(), '', connect: (m, d) => FakeApi(m, d))..machines.add(machine);
      final nav = Nav();
      addTearDown(() async {
        await tester.pumpWidget(const SizedBox());
        app.dispose();
        nav.dispose();
      });
      await tester.pumpWidget(PitoApp(app, nav: nav));
      await tester.pumpAndSettle();
      final context = tester.state<NavigatorState>(find.byType(Navigator).first).overlay!.context;
      final prompt = askNotifications(context, app);
      await tester.pumpAndSettle();
      await tester.tap(find.text(accept ? 'Turn on' : 'Never mind'));
      await tester.pumpAndSettle();
      await prompt;
      expect(device.background, accept);
      expect(device.enabledAtCheck, accept ? true : null);
      expect(nav.section, check ? Section.settings : Section.main);
      expect(find.byType(Notices), check ? findsOneWidget : findsNothing);
    });
  }

  Future<(AppState, FakeApi)> openMachine(WidgetTester tester, {bool viewer = false}) async {
    tester.view
      ..physicalSize = const Size(390, 844)
      ..devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final device = FakeDevice(), api = FakeApi(machine, device);
    if (viewer) api.permissions.value = {'view'};
    api.answers['/machine'] = {
      'core': {
        'version': '0.6.0',
        'platform': 'windows',
        'features': ['alerts', 'alert_settings', 'alert_events'],
      },
    };
    api.answers['/services'] = {'services': [], 'errors': []};
    api.answers['/monitor'] = {'started': now, 'last_sample': now, 'interval': 30, 'sources': []};
    api.answers['/alerts/settings'] = {
      'disk': 90,
      'ram': 90,
      'cpu': 90,
      'temperature': 85,
      'clear': {},
      'minutes': 5,
      'ignore': [],
    };
    final app = AppState(device, NoFile(), '', connect: (_, _) => api)..machines.add(machine);
    app.prefs.motion = 0;
    final nav = Nav()
      ..section = Section.settings
      ..settings = 3;
    addTearDown(() async {
      await tester.pumpWidget(const SizedBox());
      app.dispose();
      nav.dispose();
    });
    await tester.pumpWidget(PitoApp(app, nav: nav));
    await tester.pumpAndSettle();
    await tester.tap(find.text(machine.name).last);
    await tester.pumpAndSettle();
    return (app, api);
  }

  testWidgets('limit and recovery sliders support coarse and fine adjustments', (tester) async {
    final (_, api) = await openMachine(tester);
    final sliders = find.byType(Slider);
    expect(sliders, findsNWidgets(6));
    final limit = sliders.first, recovery = sliders.at(1);
    await tester.ensureVisible(limit);
    await tester.pumpAndSettle();
    final bounds = tester.getRect(limit);
    await tester.tapAt(Offset(bounds.left + bounds.width * .7, bounds.center.dy));
    await tester.pumpAndSettle();
    final coarse = tester.widget<Slider>(limit).value;
    expect(coarse, closeTo(70, 4));
    final semantics = tester.getSemantics(limit).getSemanticsData();
    expect(semantics.label, contains('CPU'));
    expect(semantics.value, '${coarse.round()}');
    expect(semantics.increasedValue, '${coarse.round() + 1}');
    expect(semantics.decreasedValue, '${coarse.round() - 1}');
    expect(tester.widget<Slider>(recovery).max, coarse - 1);
    final plus = find.bySemanticsLabel('Increase CPU · Limit (%)');
    await tester.ensureVisible(plus);
    await tester.pumpAndSettle();
    await tester.tap(plus);
    await tester.pumpAndSettle();
    expect(tester.widget<Slider>(limit).value, coarse + 1);
    await tester.ensureVisible(recovery);
    await tester.pumpAndSettle();
    await tester.tap(recovery);
    await tester.pumpAndSettle();
    final low = tester.widget<Slider>(recovery).value;
    expect(low, closeTo(coarse / 2, 1));
    final minus = find.bySemanticsLabel('Decrease CPU · Recovery (%)');
    await tester.ensureVisible(minus);
    await tester.pumpAndSettle();
    await tester.tap(minus);
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.text('Save'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();
    expect(api.calls.singleWhere((c) => c.$1 == 'PUT').$3, {'cpu': coarse + 1, 'clear': {'cpu': low - 1}});
  });

  testWidgets('a viewer can change local choices and inspect monitoring but cannot write shared settings', (
    tester,
  ) async {
    final (app, api) = await openMachine(tester, viewer: true);
    expect(find.byType(Slider), findsNothing);
    expect(find.text('Monitoring is running'), findsOneWidget);
    expect(find.text('Temperature'), findsNothing);
    expect(find.text('Low battery'), findsNothing);
    expect(find.text('Save'), findsNothing);
    final ram = find.widgetWithText(SwitchItem, 'RAM');
    expect(tester.widget<SwitchItem>(ram.last).onChange, isNull);
    await tester.tap(ram.first);
    await tester.pumpAndSettle();
    expect(app.noticesFor(machine.id).choices, isNot(contains('ram')));
    expect(api.calls.where((c) => c.$1 == 'PUT'), isEmpty);
    Navigator.pop(tester.element(ram.first));
    await tester.pumpAndSettle();
    app.openNotice!(machine.id, 'report');
    await tester.pumpAndSettle();
    expect(tester.widget<HistoryLoad>(find.byType(HistoryLoad)).days, 1);
  });
}
