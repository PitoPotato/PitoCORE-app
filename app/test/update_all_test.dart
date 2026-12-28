import 'dart:async';

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pitocore/core/api.dart';
import 'package:pitocore/core/app_state.dart';
import 'package:pitocore/core/live.dart';
import 'package:pitocore/core/update_all.dart';
import 'package:pitocore/main.dart';
import 'package:pitocore/screens/updates.dart';
import 'package:pitocore/ui/glass.dart';
import 'package:pitocore/ui/nav.dart';

import 'fakes.dart';

/// A core that updates itself, and its app when it is a PC, within a few questions.
class _Core extends FakeApi {
  _Core(super.machine, super.device,
      {this.version = '1.0.0', this.features = const ['updates'], this.app, this.coreEnd = 'done', this.appEnd = 'done', this.refuse});

  String version;
  final List<String> features;
  final String coreEnd, appEnd;
  final String? refuse;
  Json? app;

  String? coreState, appState;
  bool down = false, away = false;
  var questions = 0, unlocks = 0, thenApp = false;
  List<String> get posts => [for (final (method, path, _) in calls) if (method == 'POST' && path != '/updates/check') path];

  @override
  Future<void> unlock() async {
    unlocks++;
    unlocked.value = true;
  }

  @override
  Future<void> reuseUnlock() async => unlocked.value = true;

  @override
  Future<dynamic> call(String method, String path, {Map<String, String>? query, Object? body, bool ask = true}) async {
    if (down) throw const ApiError('offline');
    if (path == '/machine') {
      return {
        'core': {'version': version, 'platform': app == null ? 'linux' : 'windows',
          'features': [...features, if (app != null && version == '1.1.0') 'app_update']},
      };
    }
    if (path == '/services') return {'services': [], 'errors': []};
    if (method == 'POST') {
      calls.add((method, path, body));
      if (path == '/updates/core') {
        if (refuse != null) throw ApiError(refuse!);
        coreState = 'updating';
        thenApp = (body as Json)['app'] == true;
        questions = 0;
      }
      if (path == '/updates/app') {
        appState = 'updating';
        questions = 0;
      }
      return null;
    }
    if (path != '/updates') return super.call(method, path, query: query, body: body, ask: ask);
    questions++;
    if (coreState == 'updating') {
      if (questions == 2) throw const ApiError('offline');
      if (questions > 3) {
        coreState = coreEnd;
        if (coreEnd == 'done') version = '1.1.0';
        if (thenApp) appState = 'updating';
        questions = 0;
      }
    } else if (appState == 'updating' && questions > 2) {
      appState = appEnd;
      if (appEnd == 'done') app = {'version': '1.1.0'};
    }
    final hasApp = app != null && (features.contains('app_update') || version == '1.1.0');
    return {
      'core': {
        'version': version, 'available': version == '1.0.0' ? '1.1.0' : null, 'can_update': true, 'state': coreState,
        'error': coreState == 'rolled_back' ? 'The installed core did not pass its check' : null, 'finished': 1798135600,
      },
      if (hasApp)
        'windows_app': {
          'can_update': true, 'available': app!['version'] == '1.1.0' ? null : '1.1.0', 'state': appState,
          'error': appState == 'failed' ? 'app_unsaved' : null, 'finished': 1798135600, ...app!,
        },
    };
  }
}

Machine _named(String letter, String name) =>
    Machine(id: letter * 32, url: 'https://$name.example.ts.net', deviceId: 'd', keyId: 'k$letter', name: name);

void main() {
  late FakeDevice device;
  late Map<String, _Core> cores;
  late AppState state;

  Future<List<Live>> prepare(WidgetTester tester, List<_Core> all) async {
    cores = {for (final core in all) core.machine.id: core};
    state = AppState(device, NoFile(), '', connect: (machine, _) => cores[machine.id]!)
      ..machines.addAll([for (final core in all) core.machine]);
    state.prefs.motion = 0;
    final lives = [for (final machine in state.machines) state.liveOf(machine)];
    await tester.pump();
    for (final live in lives) {
      await live.loadUpdates();
    }
    addTearDown(state.dispose);
    return lives;
  }

  Phase? phase(Live live) => state.updateAll.runs[live.api.machine.id]?.step;

  setUp(() => device = FakeDevice());

  testWidgets('machines update at the same time and one failure stops no other', (tester) async {
    final lives = await prepare(tester, [
      _Core(_named('a', 'good'), device),
      _Core(_named('b', 'bad'), device, coreEnd: 'rolled_back'),
      _Core(_named('c', 'busy'), device, refuse: 'jobs_running'),
      _Core(_named('d', 'pc'), device, app: {'version': '1.0.0'}),
    ]);
    unawaited(state.updateAll.start(lives));
    await tester.pump();
    expect([for (final live in lives.take(2)) phase(live)], [Phase.core, Phase.core]);
    expect(state.updateAll.running, isTrue);
    await tester.pump(const Duration(seconds: 3));
    for (var i = 0; i < 20; i++) {
      await tester.pump(const Duration(seconds: 3));
    }
    expect([for (final live in lives) phase(live)], [Phase.done, Phase.failed, Phase.failed, Phase.done]);
    expect(state.updateAll.runs['c' * 32]!.error!.code, 'jobs_running');
    expect(state.updateAll.running, isFalse);
    // An old core learns to update the app with its own update.
    expect(cores['d' * 32]!.posts, ['/updates/core', '/updates/app']);
    expect(state.alerts.where((alert) => alert.kind == AlertKind.offline), isEmpty);
  });

  testWidgets('a core that knows the app goes on with it by itself', (tester) async {
    final lives = await prepare(tester, [
      _Core(_named('a', 'pc'), device, features: ['updates', 'app_update'], app: {'version': '1.0.0'}),
    ]);
    unawaited(state.updateAll.start(lives));
    for (var i = 0; i < 20; i++) {
      await tester.pump(const Duration(seconds: 3));
    }
    expect(phase(lives.single), Phase.done);
    expect(cores['a' * 32]!.posts, ['/updates/core']);
    expect((cores['a' * 32]!.calls.firstWhere((call) => call.$2 == '/updates/core').$3 as Json)['app'], isTrue);
  });

  testWidgets('unsaved work on the PC is told on this device', (tester) async {
    final lives = await prepare(tester, [
      _Core(_named('a', 'pc'), device, version: '1.1.0', app: {'version': '1.0.0'}, appEnd: 'failed'),
    ]);
    unawaited(state.updateAll.start(lives));
    for (var i = 0; i < 10; i++) {
      await tester.pump(const Duration(seconds: 3));
    }
    expect(state.updateAll.runs.values.single.error!.code, 'app_unsaved');
    expect(cores['a' * 32]!.posts, ['/updates/app']);
  });

  testWidgets('what cannot be updated says why', (tester) async {
    final lives = await prepare(tester, [
      _Core(_named('a', 'off'), device)..down = true,
      _Core(_named('b', 'guest'), device)..permissions.value = {'view', 'control'},
      _Core(_named('c', 'new'), device, version: '1.1.0'),
    ]);
    expect([for (final live in lives) Offer(live).hold], [Hold.offline, Hold.permission, null]);
    expect([for (final live in lives) Offer(live).ready], [false, false, false]);
  });

  testWidgets('one prompt unlocks all, and backing out starts nothing', (tester) async {
    final lives = await prepare(tester, [_Core(_named('a', 'one'), device), _Core(_named('b', 'two'), device)]);
    for (final live in lives) {
      live.api.unlocked.value = false;
    }
    unawaited(state.updateAll.start(lives));
    for (var i = 0; i < 10; i++) {
      await tester.pump(const Duration(seconds: 3));
    }
    expect(cores['a' * 32]!.unlocks + cores['b' * 32]!.unlocks, 1);

    final locked = _Cancelled(_named('c', 'three'), device);
    final others = await prepare(tester, [locked, _Core(_named('d', 'four'), device)]);
    locked.unlocked.value = false;
    await expectLater(state.updateAll.start(others), throwsA(isA<ApiError>()));
    expect(cores['d' * 32]!.posts, isEmpty);
    expect(state.updateAll.runs, isEmpty);
    expect(state.updateAll.running, isFalse);
  });

  for (final width in [390.0, 1280.0]) {
    testWidgets('the page leaves out a machine at width $width', (tester) async {
      tester.view
        ..physicalSize = Size(width, 1400)
        ..devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final nav = Nav()
        ..section = Section.settings
        ..settings = updatesPart;
      addTearDown(nav.dispose);
      await prepare(tester, [
        _Core(_named('a', 'server'), device),
        _Core(_named('b', 'pc'), device, app: {'version': '1.0.0'}, features: ['updates', 'app_update']),
      ]);
      state.prefs.looked = true;
      await tester.pumpWidget(PitoApp(state, nav: nav));
      await tester.pumpAndSettle();
      expect(find.text('Update all'), findsOneWidget);
      expect(find.textContaining('App 1.0.0 to 1.1.0'), findsOneWidget);
      await tester.tap(find.widgetWithText(SwitchItem, 'pc'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Update selected'));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(Act, 'Update').last);
      await tester.pump(const Duration(milliseconds: 400));
      expect(find.text('Updating the core…'), findsOneWidget);
      for (var i = 0; i < 10; i++) {
        await tester.pump(const Duration(seconds: 3));
      }
      await tester.pumpAndSettle();
      expect(cores['a' * 32]!.posts, ['/updates/core']);
      expect(cores['b' * 32]!.posts, isEmpty);
      expect(find.text('Updated'), findsOneWidget);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
    });
  }
}

class _Cancelled extends _Core {
  _Cancelled(super.machine, super.device);

  @override
  Future<void> unlock() async => throw const ApiError('cancelled');
}
