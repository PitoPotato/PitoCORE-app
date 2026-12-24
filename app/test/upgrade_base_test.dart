import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pitocore/core/api.dart';
import 'package:pitocore/core/app_state.dart';
import 'package:pitocore/core/live.dart';
import 'package:pitocore/main.dart';
import 'package:pitocore/screens/docker.dart';
import 'package:pitocore/ui/nav.dart';

import 'fakes.dart';

void main() {
  test('a core without metadata keeps all existing machine sections', () async {
    final api = FakeApi(machine, FakeDevice());
    final live = Live(api, onAlert: (_) {});
    addTearDown(live.dispose);
    await live.refresh();
    expect(live.machine, isNotNull);
    expect(live.core, isNull);
    expect(sectionsOf(live), Section.machine);

    final snapshot = api.answers['/machine'] as Json;
    snapshot['core'] = {
      'version': '0.3.0',
      'platform': 'linux',
      'features': ['agents', 'alerts', 'jobs'],
    };
    await live.refresh();
    expect(live.core!.version, '0.3.0');
    expect(live.core!.platform, 'linux');
    expect(live.core!.has('agents'), isTrue);
    expect(live.core!.has('docker'), isFalse);
    expect(sectionsOf(live), [Section.overview, Section.files, Section.terminal, Section.ai, Section.system]);
  });

  testWidgets('a server that stays silent in the background is reported once and then recovers', (tester) async {
    final api = SilentApi(machine, FakeDevice());
    final alerts = <Alert>[];
    final live = Live(api, onAlert: alerts.add);
    addTearDown(live.dispose);
    await live.refresh();
    live.start(polling: false);
    await tester.pump();
    api.silent = true;
    live.networkAvailable();
    await tester.pump(const Duration(seconds: 60));
    expect(alerts.where((alert) => alert.kind == AlertKind.offline), isEmpty);
    for (var i = 0; i < 20; i++) {
      await tester.pump(const Duration(seconds: 60));
    }
    expect(alerts.where((alert) => alert.kind == AlertKind.offline), hasLength(1));
    api.silent = false;
    for (var i = 0; i < 6; i++) {
      await tester.pump(const Duration(seconds: 60));
    }
    expect(live.problem, isNull);
    live.stop();
  });

  for (final size in [const Size(390, 844), const Size(1280, 800)]) {
    testWidgets('an open section returns to overview when its feature disappears at width ${size.width}', (tester) async {
      tester.view
        ..physicalSize = size
        ..devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final device = FakeDevice();
      final api = FakeApi(machine, device);
      final snapshot = api.answers['/machine'] as Json;
      final state = AppState(device, NoFile(), '', connect: (_, _) => api)..machines.add(machine);
      final nav = Nav()..section = Section.overview;
      addTearDown(() async {
        await tester.pumpWidget(const SizedBox());
        state.dispose();
        nav.dispose();
      });
      state.prefs.motion = 0;

      await tester.pumpWidget(PitoApp(state, nav: nav));
      await tester.pumpAndSettle();
      expect(find.textContaining('older PitoCORE'), findsOneWidget);
      await nav.open(Section.docker);
      await tester.pumpAndSettle();
      expect(find.byType(DockerScreen), findsOneWidget);

      snapshot['core'] = {'version': '0.3.0', 'platform': 'windows', 'features': ['alerts', 'jobs']};
      await state.live!.refresh();
      await tester.pumpAndSettle();
      expect(nav.section, Section.overview);
      expect(find.byType(DockerScreen), findsNothing);
      expect(find.text('Docker'), findsNothing);
      expect(find.text('AI'), findsNothing);
      expect(find.textContaining('older PitoCORE'), findsNothing);

      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.digit2);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pumpAndSettle();
      expect(nav.section, Section.files);
    });
  }
}

class SilentApi extends FakeApi {
  SilentApi(super.machine, super.device);

  var silent = false;

  @override
  Future<WebSocket> socket(String path, {Map<String, String>? query, bool ask = true}) async {
    if (silent) throw const ApiError('offline');
    return FakeSocket(jsonEncode({'type': 'hello', 'stream': 's', 'counter': 1, 'data': null}));
  }

  @override
  Future<dynamic> call(String method, String path, {Map<String, String>? query, Object? body, bool ask = true}) {
    if (silent) throw const ApiError('offline');
    return super.call(method, path, query: query, body: body, ask: ask);
  }
}
