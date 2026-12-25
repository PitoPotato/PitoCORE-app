import 'dart:io';

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pitocore/core/api.dart';
import 'package:pitocore/core/app_state.dart';
import 'package:pitocore/core/live.dart';
import 'package:pitocore/main.dart';
import 'package:pitocore/screens/files.dart';
import 'package:pitocore/screens/machines.dart';
import 'package:pitocore/ui/nav.dart';

import 'fakes.dart';

Machine fixture(String id, String name) =>
    Machine(id: id, name: name, url: 'https://fixture.example.invalid', deviceId: 'fixture', keyId: id);

void main() {
  test('remote Windows paths preserve drive roots and backslashes', () {
    expect(remoteParent(r'C:\'), r'C:\');
    expect(remoteParent(r'C:\Việt.txt'), r'C:\');
    expect(remoteParent(r'D:\Tài liệu\Thư mục\Việt.txt'), r'D:\Tài liệu\Thư mục');
    expect(remoteParent('/home/user/folder/file.txt'), '/home/user/folder');
    expect(remoteParent(r'/home/user/with\backslash.txt'), '/home/user');
  });

  test('old cores retain existing sections and Windows selects C as the main disk', () {
    final api = FakeApi(fixture('old', 'Orchard PC'), FakeDevice());
    final live = Live(api, onAlert: (_) {});
    addTearDown(live.dispose);
    expect(live.terminalWindows, isTrue);
    expect(sectionsOf(live), Section.machine);
    final snapshot = {
      'core': {'platform': 'windows', 'version': '0.3.0', 'features': <String>[]},
      'disks': [
        {'device': 'D:', 'mount': r'D:\', 'percent': 30},
        {'device': 'C:', 'mount': r'C:\', 'percent': 60},
      ],
      'temperature': null,
    };
    expect(Readings(snapshot).diskPercent, 60);
    live.core = CoreInfo(snapshot['core']! as Json);
    expect(live.terminalWindows, isFalse);
    expect(sectionsOf(live), [Section.overview, Section.files, Section.terminal, Section.ai, Section.system]);
  });

  testWidgets('sleeping PC uses the remembered relay and reports recovery', (tester) async {
    tester.view
      ..physicalSize = const Size(390, 844)
      ..devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final sleeping = fixture('pc', 'Harbor PC')
      ..rememberNetwork([
        {'name': 'Ethernet', 'mac': '02:00:00:00:00:10', 'wired': true, 'up': true},
      ])
      ..wakeRelay = 'preferred';
    final restored = Machine.fromJson(sleeping.toJson());
    expect(restored.network, sleeping.network);
    expect(restored.wakeRelay, 'preferred');
    final device = FakeDevice();
    final other = FakeApi(fixture('other', 'Orchard Server'), device);
    final preferred = FakeApi(fixture('preferred', 'Cedar Server'), device);
    final target = SleepingApi(restored, device);
    for (final relay in [other, preferred]) {
      (relay.answers['/machine'] as Json)['core'] = {
        'platform': 'linux', 'version': '0.3.0', 'features': ['wake'],
      };
    }
    final apis = {for (final api in [target, other, preferred]) api.machine.id: api};
    final state = AppState(device, NoFile(), '', connect: (m, _) => apis[m.id]!)
      ..machines.addAll([target.machine, other.machine, preferred.machine]);
    state.prefs.motion = 0;
    final nav = Nav()..section = Section.overview;
    final live = state.live!;
    state.liveOf(other.machine);
    state.liveOf(preferred.machine);
    addTearDown(() async {
      await tester.pumpWidget(const SizedBox());
      state.dispose();
      nav.dispose();
    });
    await tester.pumpWidget(PitoApp(state, nav: nav));
    await tester.pump();
    expect(live.problem?.code, 'offline');
    await tester.tap(find.widgetWithText(WakeButton, 'Wake this machine'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Send wake signal'));
    await tester.pump();
    final call = preferred.calls.singleWhere((call) => call.$2 == '/wake');
    expect(call.$1, 'POST');
    expect(call.$3, {'mac': '02:00:00:00:00:10'});
    expect(other.calls.where((call) => call.$2 == '/wake'), isEmpty);
    expect(find.textContaining('Waiting for the machine'), findsOneWidget);
    target.sleeping = false;
    await tester.pump(const Duration(seconds: 4));
    await tester.pump();
    expect(find.text('The machine is connected.'), findsOneWidget);
  });

  testWidgets('Windows file browser follows crumbs and preserves the requested drive path', (tester) async {
    tester.view
      ..physicalSize = const Size(390, 844)
      ..devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final device = FakeDevice();
    final api = DriveApi(fixture('drive-pc', 'Harbor PC'), device);
    (api.answers['/machine'] as Json)['core'] = {
      'platform': 'windows', 'version': '0.3.0', 'features': ['wake', 'remote_screen'],
    };
    final state = AppState(device, NoFile(), '', connect: (_, _) => api)..machines.add(api.machine);
    state.prefs.motion = 0;
    final nav = Nav()..section = Section.files;
    addTearDown(() async {
      await tester.pumpWidget(const SizedBox());
      state.dispose();
      nav.dispose();
    });
    await tester.pumpWidget(PitoApp(state, nav: nav));
    await tester.pumpAndSettle();
    expect(api.folders.last, r'C:\data');
    await tester.tap(find.text('Tài liệu'));
    await tester.pumpAndSettle();
    expect(api.folders.last, r'C:\data\Tài liệu');
    await tester.tap(find.bySemanticsLabel(r'C:\data'));
    await tester.pumpAndSettle();
    expect(api.folders.last, r'C:\data');
  });

  for (final size in [const Size(390, 844), const Size(1280, 800)]) {
    testWidgets('Windows hides unsupported actions at width ${size.width}', (tester) async {
      tester.view
        ..physicalSize = size
        ..devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final device = FakeDevice();
      final api = DriveApi(fixture('windows', 'Harbor PC'), device);
      (api.answers['/machine'] as Json)['core'] = {
        'platform': 'windows', 'version': '0.3.0', 'features': ['wake', 'remote_screen'],
      };
      final state = AppState(device, NoFile(), '', connect: (_, _) => api)..machines.add(api.machine);
      state.prefs.motion = 0;
      final nav = Nav()..section = Section.files;
      addTearDown(() async {
        await tester.pumpWidget(const SizedBox());
        state.dispose();
        nav.dispose();
      });
      await tester.pumpWidget(PitoApp(state, nav: nav));
      await tester.pumpAndSettle();
      await tester.tap(find.bySemanticsLabel('Options for Tài liệu'));
      await tester.pumpAndSettle();
      expect(find.text('Rename'), findsOneWidget);
      expect(find.text('Move to trash'), findsNothing);
      Navigator.of(tester.element(find.text('Rename'))).pop();
      await tester.pumpAndSettle();
      await nav.open(Section.system);
      await tester.pumpAndSettle();
      expect(find.text('Processes'), findsOneWidget);
      expect(find.text('Ports'), findsNothing);
      expect(find.text('Open ports'), findsNothing);
      await nav.go(() {
        nav.section = Section.terminal;
        nav.session = r'$1';
      });
      await tester.pumpAndSettle();
      expect(find.text('claude'), findsWidgets);
      expect(find.text('Split pane'), findsNothing);
      expect(find.bySemanticsLabel('Panes in this window'), findsNothing);
      expect(find.bySemanticsLabel('Send file'), findsNothing);
      expect(find.text('Send file'), findsNothing);
      expect(api.calls.where((c) => c.$2.contains('/windows') || c.$2 == '/ports'), isEmpty);
      await api.terminal.end(4005);
      await tester.pumpAndSettle();
      expect(find.text('Another device opened this terminal session.'), findsOneWidget);
      await tester.pump(const Duration(seconds: 8));
      expect(api.attachments, 1);
    });
  }
}

class SleepingApi extends FakeApi {
  SleepingApi(super.machine, super.device);

  bool sleeping = true;

  @override
  Future<dynamic> call(String method, String path, {Map<String, String>? query, Object? body, bool ask = true}) async {
    if (path == '/machine' && sleeping) throw const ApiError('offline');
    return super.call(method, path, query: query, body: body, ask: ask);
  }
}

class DriveApi extends FakeApi {
  DriveApi(super.machine, super.device);

  final folders = <String>[];
  final terminal = FakeSocket(const [0x4f, 0x4b]);
  var attachments = 0;

  @override
  Future<WebSocket> socket(String path, {Map<String, String>? query, bool ask = true}) async {
    if (path.endsWith('/attach')) {
      attachments++;
      return terminal;
    }
    return super.socket(path, query: query, ask: ask);
  }

  @override
  Future<dynamic> call(String method, String path, {Map<String, String>? query, Object? body, bool ask = true}) async {
    if (path == '/files/places') return {'places': [r'C:\data']};
    if (path == '/files/list') {
      final folder = query!['path']!;
      folders.add(folder);
      return {
        'path': folder,
        'parent': folder == r'C:\data' ? null : r'C:\data',
        'entries': [
          if (folder == r'C:\data') <String, dynamic>{
        'name': 'Tài liệu', 'path': r'C:\data\Tài liệu', 'folder': true,
          },
        ],
      };
    }
    return super.call(method, path, query: query, body: body, ask: ask);
  }
}
