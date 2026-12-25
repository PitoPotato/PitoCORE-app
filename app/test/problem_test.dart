import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart' show TextField;
import 'package:pitocore/main.dart';
import 'package:pitocore/screens/problem.dart';
import 'package:pitocore/ui/nav.dart';
import 'package:pitocore/core/api.dart';
import 'package:pitocore/core/app_state.dart';
import 'package:pitocore/core/live.dart';
import 'package:pitocore/core/problem.dart';
import 'package:pitocore/core/redact.dart';
import 'package:pitocore/core/updates.dart' show appVersion;

import 'fakes.dart';

class _ReportDevice extends FakeDevice {
  late void Function() requestQuit;
  final exits = <String>[];
  @override
  set onQuit(void Function() handler) => requestQuit = handler;
  @override
  Future<void> cancelQuit() async => exits.add('cancel');
  @override
  Future<void> quit() async => exits.add('quit');

  String? opened;
  @override
  Future<void> open(String url) async => opened = url;
}

void main() {
  testWidgets('cancelling the unsaved work question clears the pending quit reason', (tester) async {
    final device = _ReportDevice(), nav = Nav();
    final app = AppState(device, NoFile(), '');
    addTearDown(() async {
      await tester.pumpWidget(const SizedBox());
      app.dispose();
      nav.dispose();
    });
    await tester.pumpWidget(PitoApp(app, nav: nav));
    nav.leaving = () async => false;
    device.requestQuit();
    await tester.pumpAndSettle();
    expect(device.exits, ['cancel']);
    nav.leaving = () async => true;
    device.requestQuit();
    await tester.pumpAndSettle();
    expect(device.exits, ['cancel', 'quit']);
  });

  testWidgets(
    'only a reviewed draft leaves the page and edits remove the original description',
    (tester) async {
      final device = _ReportDevice(), api = FakeApi(machine, device);
      final app = AppState(device, NoFile(), '', connect: (_, _) => api)
        ..machines.add(machine);
      app.prefs.motion = 0;
      final nav = Nav();
      String? copied;
      final messenger = tester.binding.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
        if (call.method == 'Clipboard.setData') copied = call.arguments['text'];
        return null;
      });
      addTearDown(() async {
        messenger.setMockMethodCallHandler(SystemChannels.platform, null);
        await tester.pumpWidget(const SizedBox());
        nav.dispose();
        app.dispose();
      });
      await tester.pumpWidget(PitoApp(app, nav: nav));
      await tester.pumpAndSettle();
      reportProblem(tester.element(find.byType(Text).first));
      await tester.pumpAndSettle();
      expect(find.text('Open GitHub'), findsNothing);
      await tester.enterText(find.byType(TextField), 'original token=fiction');
      Future<void> tap(String name) async {
        tester.testTextInput.hide();
        FocusManager.instance.primaryFocus?.unfocus();
        await tester.pumpAndSettle();
        await tester.ensureVisible(find.text(name));
        await tester.pumpAndSettle();
        await tester.tap(find.text(name));
        await tester.pumpAndSettle();
      }

      await tap('Review report');
      expect(device.opened, isNull);
      expect(copied, isNull);
      expect(api.calls.where((call) => call.$2 == '/diagnostics'), isEmpty);
      expect(
        tester.widget<TextField>(find.byType(TextField)).controller!.text,
        isNot(contains('fiction')),
      );
      await tester.enterText(find.byType(TextField), 'edited report');
      await tap('Open GitHub');
      expect(copied, 'edited report');
      expect(device.opened, isNotNull);
      expect(device.opened, isNot(contains('original')));
      expect(device.opened, isNot(contains('edited')));
    },
  );

  test('shared hiding cases, idempotence and large lines', () {
    for (final row in jsonDecode(
      File('../core/tests/redaction.json').readAsStringSync(),
    )) {
      final value = redact(row[0]);
      for (final forbidden in row[1]) {
        expect(value, isNot(contains(forbidden)));
      }
      if (row.length == 3) {
        for (final required in row[2]) {
          expect(value, contains(required));
        }
      }
      expect(redact(value), value);
    }
    final long = 'x' * 1048576;
    final timer = Stopwatch()..start();
    expect(redact(long), '<secret-1>');
    expect(timer.elapsedMilliseconds, lessThan(800));
  });

  test('full report keeps machine identity, source names and keys out', () async {
    final m = Machine(
      id: 'fixtureid',
      name: 'Test Vault',
      url: 'https://vault.example.invalid',
      deviceId: 'fixturedevice',
      keyId: 'fixturekey',
    );
    final device = FakeDevice(), api = FakeApi(m, device);
    final state = AppState(device, NoFile(), '', connect: (_, _) => api)
      ..machines.add(m);
    addTearDown(state.dispose);
    const details =
        'Test Vault vault.example.invalid fixtureid fixturedevice fixturekey token=fiction';
    api.answers['/monitor'] = {
      'sources': [
        {'source': 'sensitive-source', 'ok': true},
      ],
    };
    api.answers['/diagnostics'] = {
      'warnings': [details],
      'private': 'not-in-report',
    };
    state.liveOf(m).core = CoreInfo({
      'platform': 'linux',
      'version': '0.6.0',
      'features': ['diagnostics', 'alert_events'],
    });
    final report = cleanReport(
      '$details\n${environment(state)}\n${await machineReport(state, m)}',
      state,
    );
    expect(report, contains('warnings'));
    expect(report, contains(appVersion));
    expect(report, contains('"features": "diagnostics, alert_events"'));
    for (final name in [
      'Test',
      'Vault',
      'vault',
      'example.invalid',
      'fixture',
      'fiction',
      'sensitive-source',
      'not-in-report',
    ]) {
      expect(report, isNot(contains(name)));
    }
  });

  test('issue includes only short description and version/platform', () {
    final url = issueUrl('☂' * 10000);
    expect(url.length, lessThan(6000));
    final uri = Uri.parse(url);
    expect(uri.path, '/PitoPotato/PitoCORE-app/issues/new');
    expect(uri.queryParameters.keys, unorderedEquals(['title', 'body']));
    expect(uri.queryParameters['body'], contains('Paste'));
  });

  test('all runner exit reasons close the marker and only an open marker is unexpected', () {
    const start = 'PitoRun 0.6.0 start=01:02:03 last=01:04:05\n';
    final source = Directory('windows/runner')
        .listSync()
        .whereType<File>()
        .where((f) => f.path.endsWith('.cpp'))
        .map((f) => f.readAsStringSync())
        .join();
    RunHistory.unexpected = false;
    for (final reason in [
      'window closed',
      'tray quit',
      'session end',
      'shutdown',
      'external quit',
      'second start',
      'update',
      'invalid update',
      'update timeout',
      'engine failed',
      'window creation failed',
      'message loop failed',
      'message loop ended',
    ]) {
      expect(source, contains('"$reason"'));
      expect(
        RunHistory.marker('${start}end=01:04:43 reason=$reason'),
        endsWith(reason),
      );
      expect(RunHistory.unexpected, isFalse);
    }
    final crash = RunHistory.marker(
      '${start}exception=0xAB module=example.dll offset=0x10',
    );
    expect(crash, contains('last=01:04:05'));
    expect(crash, contains('example.dll'));
    expect(crash, endsWith('ended without a reason'));
    expect(RunHistory.unexpected, isTrue);
  });
}
