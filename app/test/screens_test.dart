import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:pitocore/core/api.dart';
import 'package:pitocore/core/app_state.dart';
import 'package:pitocore/core/i18n.dart';
import 'package:pitocore/core/live.dart';
import 'package:pitocore/core/this_pc.dart';
import 'package:pitocore/main.dart';
import 'package:pitocore/screens/machines.dart';
import 'package:pitocore/screens/pair_phone.dart';
import 'package:pitocore/screens/terminal.dart';
import 'package:pitocore/ui/term_view.dart';
import 'package:pitocore/ui/look.dart';
import 'package:pitocore/ui/nav.dart';

import 'fakes.dart';

const _phone = Size(390, 844), _wide = Size(1280, 800);

class _MissingLocalCore extends ThisPc {
  @override
  Future<String?> machineId() async => null;
}

late FakeApi api;

/// Shows the app at one place. An overflow or an exception on the way fails the test by itself.
Future<(AppState, Nav)> show(WidgetTester tester, Size size, void Function(Nav) place,
    {bool open = true, bool paired = true, bool docker = true, double text = 1, String locale = 'en', File? file,
    void Function(FakeApi)? prepare}) async {
  addTearDown(() => loadLanguage('en'));
  await tester.runAsync(() => loadLanguage(locale));
  debugDisableShadows = false;
  tester.view
    ..physicalSize = size
    ..devicePixelRatio = 1;
  tester.platformDispatcher.textScaleFactorTestValue = text;
  addTearDown(tester.view.reset);
  addTearDown(tester.platformDispatcher.clearAllTestValues);
  final state = AppState(FakeDevice(), file ?? NoFile(), '',
      connect: (machine, device) {
        api = FakeApi(machine, device, open: open, docker: docker);
        prepare?.call(api);
        return api;
      });
  state.prefs.language = locale;
  if (paired) state.machines.add(machine);
  state.alerts.addAll([
    Alert(AlertKind.agent, 'Claude Code is waiting for you', 'Permission requested to run a command', DateTime.now()),
    Alert(AlertKind.limit, 'CPU reached 91%', 'homeserver', DateTime(2026, 12, 11), seen: true),
  ]);
  final nav = Nav();
  place(nav);
  await tester.pumpWidget(PitoApp(state, nav: nav));
  for (var i = 0; i < 12; i++) {
    await tester.pump(const Duration(milliseconds: 100));
  }
  addTearDown(() async {
    await tester.pumpWidget(const SizedBox());
    state.dispose();
  });
  return (state, nav);
}

/// Ends the app inside the test, before its timers are counted.
Future<void> finish(WidgetTester tester, AppState state) async {
  await tester.pumpWidget(const SizedBox());
  state.live?.stop();
  debugDisableShadows = true;
  await tester.pump(const Duration(seconds: 30));
}

Future<void> shot(WidgetTester tester, String name) async {
  final folder = Platform.environment['SHOTS'];
  if (folder == null) return;
  final boundary = tester.binding.renderViews.first.debugLayer! as OffsetLayer;
  await tester.runAsync(() async {
    final image = await boundary.toImage(Offset.zero & tester.view.physicalSize);
    final bytes = await image.toByteData(format: ui.ImageByteFormat.png);
    File('$folder/$name.png').writeAsBytesSync(bytes!.buffer.asUint8List());
  });
}

final _file = (FakeApi(machine, FakeDevice()).answers['/files/list']! as Json)['entries'][0] as Json;

final places = <String, void Function(Nav)>{
  'main': (_) {},
  'alerts': (n) => n.section = Section.alerts,
  for (final (i, name) in ['general', 'looks', 'display', 'notices', 'machines', 'about', 'updates', 'keys'].indexed)
    'settings-$name': (n) {
      n.section = Section.settings;
      n.settings = i;
    },
  'overview': (n) => n.section = Section.overview,
  'history': (n) {
    n.section = Section.overview;
    n.history = true;
  },
  'docker': (n) => n.section = Section.docker,
  'container': (n) {
    n.section = Section.docker;
    n.service = 'docker:rootless:webshop-web';
  },
  'files': (n) => n.section = Section.files,
  'editor': (n) {
    n.section = Section.files;
    n.file = _file;
  },
  'sessions': (n) => n.section = Section.terminal,
  'terminal': (n) {
    n.section = Section.terminal;
    n.session = r'$3';
  },
  'ai': (n) => n.section = Section.ai,
  'system': (n) => n.section = Section.system,
};

Future<void> settle(WidgetTester tester) async {
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 500));
  await tester.pump();
}

Future<void> loadScreenFonts() async {
    for (final (family, files) in const [
      ('BeVietnamPro', ['BeVietnamPro-Regular', 'BeVietnamPro-Medium', 'BeVietnamPro-SemiBold', 'BeVietnamPro-Bold']),
      ('JetBrainsMono', ['JetBrainsMonoNL-Regular', 'JetBrainsMonoNL-Bold', 'JetBrainsMonoNL-Italic']),
      ('Symbols', ['NotoSansSymbols2-Regular']),
    ]) {
      final loader = FontLoader(family);
      for (final file in files) {
        loader.addFont(Future.value(ByteData.sublistView(File('assets/fonts/$file.ttf').readAsBytesSync())));
      }
      await loader.load();
    }
}

void main() {
  setUpAll(loadScreenFonts);

  for (final MapEntry(key: name, value: place) in places.entries) {
    testWidgets('$name fits a phone and a wide window', (tester) async {
      for (final (kind, size) in [('phone', _phone), ('wide', _wide)]) {
        final (state, _) = await show(tester, size, place);
        await shot(tester, '$kind-$name');
        await finish(tester, state);
      }
    });
    for (final locale in ['de', 'hi', 'ja', 'ar']) {
      testWidgets('$name fits a phone and a wide window in $locale', (tester) async {
        for (final size in [_phone, _wide]) {
          final (state, _) = await show(tester, size, place, locale: locale);
          await finish(tester, state);
        }
      });
    }
    testWidgets('$name fits small sizes, large text and a locked server', (tester) async {
      for (final (size, text) in [(const Size(340, 640), 1.0), (_phone, 1.3), (const Size(900, 640), 1.0), (_wide, 1.3)]) {
        final (state, _) = await show(tester, size, place, text: text);
        await finish(tester, state);
      }
      final (state, _) = await show(tester, _phone, place, open: false);
      await shot(tester, 'locked-$name');
      await finish(tester, state);
    });
  }

  testWidgets('a new installation asks to pair', (tester) async {
    for (final (kind, size) in [('phone', _phone), ('wide', _wide)]) {
      final (state, _) = await show(tester, size, (_) {}, paired: false);
      expect(find.text('Pair with a server'), findsOneWidget);
      await shot(tester, '$kind-welcome');
      Object? copied;
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
        if (call.method == 'Clipboard.setData') copied = (call.arguments as Map)['text'];
        return null;
      });
      await tester.ensureVisible(find.text('Copy command'));
      await tester.tap(find.text('Copy command'));
      await tester.pump();
      await tester.pump();
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, null);
      expect(copied, endsWith('pitocore pair --allow control,files,terminal,agents,ports'));
      expect(find.text('Copied'), findsOneWidget);
      await finish(tester, state);
    }
  });

  testWidgets('a protected service stops only after its name is typed', (tester) async {
    final (state, _) = await show(tester, _phone, (n) => n.section = Section.system);
    await tester.tap(find.text('pitocore-bot'));
    await settle(tester);
    await tester.tap(find.text('Stop'));
    await tester.pumpAndSettle(const Duration(milliseconds: 50), EnginePhase.sendSemanticsUpdate, const Duration(seconds: 2));
    expect(find.textContaining('This service is protected'), findsOneWidget);
    await shot(tester, 'phone-confirm');
    final field = find.byType(TextField).last;
    await tester.enterText(field, 'pitocore');
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pump(const Duration(milliseconds: 400));
    expect(api.calls.where((c) => c.$1 == 'POST'), isEmpty);
    await tester.enterText(field, 'pitocore-bot.service');
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pump(const Duration(milliseconds: 400));
    final (_, path, body) = api.calls.singleWhere((c) => c.$1 == 'POST');
    expect(path, '/services/systemd%3Ax%3Apitocore-bot.service/stop');
    expect(body, {'confirm': 'pitocore-bot.service'});
    await finish(tester, state);
  });

  testWidgets('allowing a command answers that request only', (tester) async {
    final (state, _) = await show(tester, _phone, (n) => n.section = Section.ai);
    await tester.tap(find.text('Allow'));
    await tester.pump(const Duration(milliseconds: 100));
    final (_, path, body) = api.calls.singleWhere((c) => c.$1 == 'POST');
    expect(path, '/agents/requests/r1');
    expect(body, {'decision': 'allow'});
    expect(find.text('Allow'), findsNothing);
    await finish(tester, state);
  });

  testWidgets('a question sends the chosen labels', (tester) async {
    final (state, _) = await show(tester, _wide, (n) => n.section = Section.ai);
    await tester.ensureVisible(find.text('Integration'));
    await tester.tap(find.text('Unit'));
    await tester.tap(find.text('Integration'));
    await tester.pump();
    await tester.ensureVisible(find.text('Answer'));
    await tester.tap(find.text('Answer'));
    await tester.pump(const Duration(milliseconds: 100));
    final (_, path, body) = api.calls.lastWhere((c) => c.$2.contains('/requests/'));
    expect(path, '/agents/requests/r2');
    expect(body, {
      'decision': 'allow',
      'answers': {
        'Which checks?': ['Unit', 'Integration']
      }
    });
    await finish(tester, state);
  });

  testWidgets('the keyboard leaves the room to the terminal', (tester) async {
    final (state, _) = await show(tester, _phone, places['terminal']!);
    expect(find.text('main'), findsOneWidget);
    tester.view.viewInsets = const FakeViewPadding(bottom: 320);
    await tester.pump();
    await tester.pump();
    expect(find.text('main'), findsNothing);
    expect(find.bySemanticsLabel('Docker'), findsNothing);
    expect(tester.getBottomLeft(find.byType(KeyRows)).dy, closeTo(844 - 320 - 8, 1));
    await finish(tester, state);
  });

  testWidgets('a hook can hand the question to its terminal', (tester) async {
    final (state, nav) = await show(tester, _phone, places['ai']!);
    await tester.tap(find.text('Answer in the terminal').first);
    await settle(tester);
    expect(nav.section, Section.terminal);
    expect(nav.session, r'$1');
    expect(find.byType(TermView), findsOneWidget);
    await finish(tester, state);
  });

  testWidgets('a phone scans from the main page and is told in place when it cannot', (tester) async {
    final (state, _) = await show(tester, _phone, (_) {});
    final device = state.device as FakeDevice..scanProblem = 'scan_failed';
    expect(tester.getRect(find.byType(ScanItem)).bottom < 844 - 100, true);
    await tester.tap(find.byType(ScanItem));
    await settle(tester);
    expect(device.scans, 1);
    expect(find.textContaining("Couldn't open the scanner"), findsOneWidget);
    expect(find.byType(SnackBar), findsNothing);
    device.scanProblem = null;
    await tester.tap(find.text('Scan code'));
    await settle(tester);
    expect(device.scans, 2);
    expect(find.textContaining("Couldn't open the scanner"), findsNothing);
    await shot(tester, 'phone-pair-sheet');
    await finish(tester, state);
  });

  testWidgets('the app on Windows offers to pair a phone', (tester) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.windows;
    thisPc = _MissingLocalCore.new;
    try {
      for (final place in ['main', 'settings-machines']) {
        final (state, _) = await show(tester, _wide, places[place]!);
        expect(find.byType(ScanItem), findsNothing);
        expect(find.text('Let a phone control this PC'), findsNothing);
        await shot(tester, 'windows-$place-phone');
        await tester.tap(find.text('Pair a new machine'));
        await settle(tester);
        expect(find.byType(PairForm), findsOneWidget);
        await shot(tester, 'windows-$place-pair');
        await tester.tap(find.text('Let a phone control this PC'));
        await settle(tester);
        expect(find.byType(PhoneForm), findsOneWidget);
        expect(find.byType(PairForm), findsNothing);
        await shot(tester, 'windows-$place-phone-form');
        await finish(tester, state);
      }
    } finally {
      thisPc = ThisPc.new;
      debugDefaultTargetPlatformOverride = null;
    }
  });

  testWidgets('the pairing page of a PC fits every language', (tester) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.windows;
    thisPc = _MissingLocalCore.new;
    try {
      for (final locale in languages.keys) {
        final (state, _) = await show(tester, const Size(900, 640), (_) {}, locale: locale, text: 1.3);
        await tester.tap(find.text(tr('Pair a new machine')));
        await settle(tester);
        await tester.tap(find.text(tr('Let a phone control this PC')));
        await settle(tester);
        expect(find.byType(PhoneForm), findsOneWidget);
        await finish(tester, state);
      }
    } finally {
      thisPc = ThisPc.new;
      debugDefaultTargetPlatformOverride = null;
    }
  });

  testWidgets('alerts are marked and cleared above a long list', (tester) async {
    for (final size in [_phone, _wide]) {
      final (state, _) = await show(tester, size, places['alerts']!);
      state.alerts.addAll([
        for (var i = 0; i < 40; i++) Alert(AlertKind.limit, 'Alert $i', 'homeserver', DateTime(2026, 12, 11)),
      ]);
      state.refreshed();
      await settle(tester);
      expect(tester.getRect(find.text('Clear all')).bottom, lessThan(260));
      await shot(tester, '${size == _phone ? 'phone' : 'wide'}-alerts-long');
      await tester.tap(find.text('Mark all as read'));
      await settle(tester);
      expect(state.unseen, 0);
      await tester.tap(find.text('Clear all'));
      await settle(tester);
      await tester.tap(find.text('Delete'));
      await settle(tester);
      expect(state.alerts, isEmpty);
      await finish(tester, state);
    }
  });

  testWidgets('the current machine stands apart from its sections in the sidebar', (tester) async {
    for (final (size, name) in [(const Size(1000, 800), 'narrow'), (_wide, 'wide')]) {
      final (state, _) = await show(tester, size, places['overview']!);
      final machine = find.bySemanticsLabel(RegExp('Current machine: homeserver'));
      expect(machine, findsOneWidget);
      await shot(tester, 'side-$name');
      await tester.tap(machine);
      await settle(tester);
      expect(find.text('Choose machine'), findsOneWidget);
      await finish(tester, state);
    }
  });

  test('the release build keeps what the scanner creates by name', () {
    expect(File('android/app/proguard-rules.pro').readAsStringSync(),
        contains('-keep class * implements com.google.firebase.components.ComponentRegistrar { void <init>(); }'));
  });

  testWidgets('leaving an edited file asks first', (tester) async {
    final (state, nav) = await show(tester, _phone, places['editor']!);
    await tester.enterText(find.byType(TextField).first, 'services: {}');
    await tester.pump();
    expect(find.textContaining('Unsaved'), findsOneWidget);
    await tester.tap(find.bySemanticsLabel('Back'));
    await settle(tester);
    await tester.tap(find.text('Never mind'));
    await settle(tester);
    expect(nav.file, isNotNull);
    await tester.tap(find.bySemanticsLabel('Back'));
    await settle(tester);
    await tester.tap(find.text('Discard'));
    await settle(tester);
    expect(nav.file, isNull);
    await finish(tester, state);
  });

  testWidgets('the app level shows every machine and opens the right one', (tester) async {
    final (state, nav) = await show(tester, _wide, (_) {});
    final other = Machine(id: 'b' * 32, url: 'https://second.example.ts.net', deviceId: 'd', keyId: 'k2', name: 'Harbor PC');
    await state.add(other);
    state.select(machine);
    await settle(tester);
    await shot(tester, 'wide-main-two');
    expect(find.text('Harbor PC'), findsOneWidget);
    await tester.tap(find.text('Harbor PC'));
    await settle(tester);
    expect(state.selected, other);
    expect(nav.section, Section.overview);
    // The same page of another machine is one press on the machine's name away.
    await nav.open(Section.files);
    await settle(tester);
    await tester.tap(find.bySemanticsLabel(RegExp('^Current machine: Harbor PC')));
    await settle(tester);
    await tester.tap(find.text('homeserver'));
    await settle(tester);
    expect(state.selected, machine);
    expect(nav.section, Section.files);
    for (final m in state.machines) {
      state.liveOf(m).stop();
    }
    await finish(tester, state);
  });

  testWidgets('quick search finds without marks and shortcuts move around', (tester) async {
    final (state, nav) = await show(tester, _wide, (_) {}, locale: 'vi');
    state.setPrefs((p) => p.layouts['side'] = 'names');
    Future<void> press(LogicalKeyboardKey key) async {
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyEvent(key);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await settle(tester);
    }

    await press(LogicalKeyboardKey.digit3);
    expect(nav.section, Section.files);
    await press(LogicalKeyboardKey.comma);
    expect(nav.section, Section.settings);
    await press(LogicalKeyboardKey.keyK);
    await tester.enterText(find.byType(TextField).last, 'he thong');
    await settle(tester);
    await shot(tester, 'wide-search');
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await settle(tester);
    expect(nav.section, Section.system);
    // A shell uses Ctrl K itself.
    await press(LogicalKeyboardKey.digit4);
    await press(LogicalKeyboardKey.keyK);
    expect(find.text('Tìm nhanh'), findsOneWidget);
    final before = state.prefs.terminal;
    await press(LogicalKeyboardKey.equal);
    expect(state.prefs.terminal, before + 1);
    await finish(tester, state);
  });

  testWidgets('a lost connection keeps the numbers and says so', (tester) async {
    final (state, _) = await show(tester, _wide, (n) => n.section = Section.overview);
    state.live!.problem = const ApiError('offline');
    state.setPrefs((_) {});
    await settle(tester);
    expect(find.textContaining('while the app reconnects'), findsOneWidget);
    expect(find.text('Long-term monitoring'), findsOneWidget);
    await shot(tester, 'wide-lost');
    state.live!.machine = null;
    state.setPrefs((_) {});
    await settle(tester);
    expect(find.textContaining('Tailscale is running on this device'), findsOneWidget);
    await shot(tester, 'wide-unreached');
    await finish(tester, state);
  });

  testWidgets('a container is deleted only when stopped, by name, and says what stays', (tester) async {
    final (state, nav) = await show(tester, _wide, (n) {
      n.section = Section.docker;
      n.service = 'docker:rootless:sandbox-worker';
    });
    await tester.tap(find.bySemanticsLabel('More actions'));
    await settle(tester);
    await tester.tap(find.text('Delete container'));
    await settle(tester);
    expect(find.textContaining('these volumes: worker-data'), findsOneWidget);
    await shot(tester, 'wide-delete');
    await tester.enterText(find.byType(TextField).last, 'sandbox-worker');
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await settle(tester);
    final (_, path, body) = api.calls.singleWhere((c) => c.$1 == 'DELETE');
    expect(path, '/docker/containers/docker%3Arootless%3Asandbox-worker');
    expect(body, {'instance': 'i', 'confirm': 'sandbox-worker'});
    expect(nav.service, isNull);
    await finish(tester, state);
  });

  testWidgets('a protected project asks for its name and says why compose cannot run', (tester) async {
    final (state, _) = await show(tester, _wide, (n) => n.section = Section.docker);
    await tester.tap(find.bySemanticsLabel('Options for project webshop'));
    await settle(tester);
    expect(find.textContaining('the project’s containers use different file lists'), findsOneWidget);
    expect(find.text('Reapply Compose file'), findsNothing);
    await shot(tester, 'wide-group');
    await tester.tap(find.text('Restart entire project'));
    await settle(tester);
    await tester.enterText(find.byType(TextField).last, 'webshop');
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await settle(tester);
    final (_, path, body) = api.calls.singleWhere((c) => c.$1 == 'POST');
    expect((path, '$body'), ('/docker/rootless/projects/webshop/restart', '{confirm: webshop}'));
    await finish(tester, state);
  });

  testWidgets('a protected container asks for its name before a setting changes', (tester) async {
    final (state, _) = await show(tester, _wide, (n) {
      n.section = Section.docker;
      n.service = 'docker:rootless:webshop-web';
    });
    final row = ((api.answers['/docker/containers']! as Json)['containers'] as List).first as Json;
    row['protected'] = true;
    addTearDown(() => row['protected'] = false);
    await tester.pump(const Duration(seconds: 5));
    await settle(tester);
    await tester.tap(find.text('Start with the server'));
    await settle(tester);
    expect(api.calls.where((c) => c.$1 == 'PATCH'), isEmpty);
    await tester.enterText(find.byType(TextField).last, 'webshop-web');
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await settle(tester);
    final (_, _, body) = api.calls.singleWhere((c) => c.$1 == 'PATCH');
    expect(body, containsPair('restart', 'no'));
    expect(body, containsPair('confirm', 'webshop-web'));
    await finish(tester, state);
  });

  for (final screen in [_phone, _wide]) {
    testWidgets('Docker offers image updates in the list and detail at width ${screen.width}', (tester) async {
      const id = 'docker:rootless:webshop-web';
      final (state, nav) = await show(tester, screen, (n) => n.section = Section.docker, prepare: (api) {
        (api.answers['/machine'] as Json)['core'] = {
          'version': '0.3.0', 'platform': 'linux', 'features': ['docker', 'image_updates'],
        };
        api.answers['/docker/updates'] = {
          'mode': 'daily', 'containers': [
            {'id': id, 'state': 'available', 'can_update': true, 'last_backup': null},
          ],
        };
        api.answers['/docker/jobs/job1'] = {
          'id': 'job1', 'state': 'done', 'output': 'The container passed its health check.',
        };
      });
      state.setPrefs((p) => p.motion = 0);
      await tester.pump();
      expect(find.byTooltip('New image available'), findsOneWidget);
      await tester.tap(find.bySemanticsLabel('Check for image updates'));
      await tester.pumpAndSettle();
      expect(find.text('Check daily'), findsOneWidget);
      Navigator.of(tester.element(find.text('Check daily'))).pop();
      await tester.pumpAndSettle();
      await tester.tap(find.text('webshop-web').hitTestable().first);
      await tester.pumpAndSettle();
      expect(nav.service, id);
      expect(find.text('New image available'), findsOneWidget);
      await tester.tap(find.text('Update').hitTestable());
      await tester.pumpAndSettle();
      await tester.tap(find.text('Update').hitTestable().last);
      await tester.pumpAndSettle();
      if (find.text('Confirm').hitTestable().evaluate().isNotEmpty) {
        await tester.enterText(find.byType(TextField).hitTestable().last, 'webshop-web');
        await tester.pump();
        await tester.tap(find.text('Confirm').hitTestable());
        await tester.pumpAndSettle();
      }
      final request = api.calls.singleWhere((call) => call.$1 == 'POST' && call.$2.endsWith('/update'));
      expect((request.$3 as Json)['without_backup'], isFalse);
      expect(find.text('The container passed its health check.'), findsOneWidget);
      await finish(tester, state);
    });
  }

  testWidgets('volume list fills in sizes and stops checking when Docker finishes', (tester) async {
    const path = '/docker/rootless/volumes';
    final (state, _) = await show(tester, _wide, (n) => n.section = Section.docker, prepare: (api) {
      final volumes = api.answers[path] as Json;
      volumes['measuring'] = true;
      (volumes['volumes'] as List).first['size'] = null;
    });
    state.setPrefs((p) => p.motion = 0);
    await tester.tap(find.text('Volumes'));
    await tester.pumpAndSettle();
    expect(find.text('worker-data'), findsOneWidget);
    expect(find.textContaining('unknown size'), findsOneWidget);
    final volumes = api.answers[path] as Json;
    volumes['measuring'] = false;
    (volumes['volumes'] as List).first['size'] = 40 << 20;
    await tester.pump(const Duration(seconds: 2));
    await tester.pump();
    expect(find.textContaining('40 MB'), findsOneWidget);
    final reads = api.calls.where((call) => call.$2 == path).length;
    expect(reads, 2);
    await tester.pump(const Duration(seconds: 20));
    expect(api.calls.where((call) => call.$2 == path).length, reads);
    await finish(tester, state);
  });

  testWidgets('an older core still shows its containers', (tester) async {
    final (state, _) = await show(tester, _wide, (n) => n.section = Section.docker, docker: false);
    expect(find.textContaining('Update the server core to manage Docker'), findsOneWidget);
    expect(find.text('webshop'), findsOneWidget);
    await shot(tester, 'wide-docker-old');
    await finish(tester, state);
  });

  testWidgets('a server that keeps Docker read-only says how to allow changes', (tester) async {
    final (state, _) = await show(tester, _wide, (n) => n.section = Section.docker);
    expect(find.textContaining('The server hasn’t enabled Docker management'), findsNothing);
    (((api.answers['/docker']! as Json)['sources'] as List).first as Json)['manage'] = false;
    await tester.pump(const Duration(seconds: 5));
    await settle(tester);
    expect(find.textContaining('The server hasn’t enabled Docker management'), findsOneWidget);
    expect(find.text('Create new'), findsNothing);
    await shot(tester, 'wide-docker-locked');
    await finish(tester, state);
  });

  testWidgets('an older core tells a phone too', (tester) async {
    final (state, _) = await show(tester, const Size(390, 844), (n) => n.section = Section.docker, docker: false);
    expect(find.textContaining('Update the server core to manage Docker'), findsOneWidget);
    await shot(tester, 'phone-docker-old');
    await finish(tester, state);
  });

  testWidgets('a new container sends what was typed', (tester) async {
    final (state, _) = await show(tester, _wide, (n) => n.section = Section.docker);
    await tester.tap(find.text('Create new'));
    await settle(tester);
    await tester.tap(find.text('Container from an image'));
    await settle(tester);
    await shot(tester, 'wide-create');
    await tester.enterText(find.byType(TextField).at(1), 'nginx:alpine');
    await tester.enterText(find.byType(TextField).at(2), 'web');
    await tester.pump();
    await tester.ensureVisible(find.text('Create and start'));
    await tester.tap(find.text('Create and start'));
    await settle(tester);
    await shot(tester, 'wide-job');
    final (_, path, body) = api.calls.singleWhere((c) => c.$1 == 'POST');
    expect(path, '/docker/rootless/containers');
    expect(body, {'image': 'nginx:alpine', 'name': 'web', 'restart': 'unless-stopped'});
    expect(find.text('Finished'), findsOneWidget);
    await finish(tester, state);
  });

  testWidgets('still pages leave no animation running', (tester) async {
    for (final motion in [0, 2]) {
      final (state, nav) = await show(tester, _wide, (_) {});
      state.setPrefs((p) => p.motion = motion);
      await nav.open(Section.settings);
      await tester.pump();
      await tester.pump(const Duration(seconds: 2));
      await tester.pump();
      expect(tester.binding.transientCallbackCount, 0, reason: 'motion $motion');
      await finish(tester, state);
    }
  });

  test('text on every colour can be read', () {
    for (final hue in Hue.values) {
      for (final ground in [hue.light, hue.deep]) {
        expect((ground.computeLuminance() + .05) / (hue.ink.computeLuminance() + .05), greaterThan(4.5), reason: hue.name);
      }
    }
  });
}
