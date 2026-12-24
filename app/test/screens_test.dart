import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:pitocore/core/api.dart';
import 'package:pitocore/core/app_state.dart';
import 'package:pitocore/core/live.dart';
import 'package:pitocore/main.dart';
import 'package:pitocore/screens/ai.dart';
import 'package:pitocore/screens/machines.dart';
import 'package:pitocore/screens/pair_phone.dart';
import 'package:pitocore/screens/terminal.dart';
import 'package:pitocore/ui/term_view.dart';
import 'package:pitocore/ui/look.dart';
import 'package:pitocore/ui/nav.dart';

import 'fakes.dart';

const _phone = Size(390, 844), _wide = Size(1280, 800);

late FakeApi api;

/// Shows the app at one place. An overflow or an exception on the way fails the test by itself.
Future<(AppState, Nav)> show(WidgetTester tester, Size size, void Function(Nav) place,
    {bool open = true, bool paired = true, bool docker = true, double text = 1, void Function(FakeApi)? prepare}) async {
  debugDisableShadows = false;
  tester.view
    ..physicalSize = size
    ..devicePixelRatio = 1;
  tester.platformDispatcher.textScaleFactorTestValue = text;
  addTearDown(tester.view.reset);
  addTearDown(tester.platformDispatcher.clearAllTestValues);
  final state = AppState(FakeDevice(), NoFile(), '',
      connect: (machine, device) {
        api = FakeApi(machine, device, open: open, docker: docker);
        prepare?.call(api);
        return api;
      });
  if (paired) state.machines.add(machine);
  state.alerts.addAll([
    Alert(AlertKind.agent, 'Claude Code đang chờ bạn', 'Xin phép chạy một việc', DateTime.now()),
    Alert(AlertKind.limit, 'CPU lên 91%', 'homeserver', DateTime(2026, 12, 11), seen: true),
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
  for (final (i, name) in ['general', 'display', 'notices', 'machines', 'about', 'keys'].indexed)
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
  'agent': (n) {
    n.section = Section.ai;
    n.agentPane = '%8';
  },
  'system': (n) => n.section = Section.system,
};

Future<void> settle(WidgetTester tester) async {
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 500));
  await tester.pump();
}

void main() {
  setUpAll(() async {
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
  });

  for (final MapEntry(key: name, value: place) in places.entries) {
    testWidgets('$name fits a phone and a wide window', (tester) async {
      for (final (kind, size) in [('phone', _phone), ('wide', _wide)]) {
        final (state, _) = await show(tester, size, place);
        await shot(tester, '$kind-$name');
        await finish(tester, state);
      }
    });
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
      expect(find.text('Ghép với máy chủ'), findsOneWidget);
      await shot(tester, '$kind-welcome');
      Object? copied;
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
        if (call.method == 'Clipboard.setData') copied = (call.arguments as Map)['text'];
        return null;
      });
      await tester.tap(find.text('Chép lệnh'));
      await tester.pump();
      await tester.pump();
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, null);
      expect(copied, endsWith('pitocore pair --allow control,files,terminal,agents,ports'));
      expect(find.text('Đã chép'), findsOneWidget);
      await finish(tester, state);
    }
  });

  testWidgets('a protected service stops only after its name is typed', (tester) async {
    final (state, _) = await show(tester, _phone, (n) => n.section = Section.system);
    await tester.tap(find.text('pitocore-bot'));
    await settle(tester);
    await tester.tap(find.text('Dừng'));
    await tester.pumpAndSettle(const Duration(milliseconds: 50), EnginePhase.sendSemanticsUpdate, const Duration(seconds: 2));
    expect(find.textContaining('dịch vụ được bảo vệ'), findsOneWidget);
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
    await tester.tap(find.text('Cho phép'));
    await tester.pump(const Duration(milliseconds: 100));
    final (_, path, body) = api.calls.singleWhere((c) => c.$1 == 'POST');
    expect(path, '/agents/requests/r1');
    expect(body, {'decision': 'allow'});
    expect(find.text('Cho phép'), findsNothing);
    await finish(tester, state);
  });

  testWidgets('a question sends the chosen labels', (tester) async {
    final (state, _) = await show(tester, _wide, (n) => n.section = Section.ai);
    await tester.ensureVisible(find.text('Integration'));
    await tester.tap(find.text('Unit'));
    await tester.tap(find.text('Integration'));
    await tester.pump();
    await tester.ensureVisible(find.text('Trả lời'));
    await tester.tap(find.text('Trả lời'));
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

  testWidgets('an agent on a phone has the helper keys above its message box', (tester) async {
    final (state, _) = await show(tester, _phone, places['agent']!);
    for (final typing in [false, true]) {
      tester.view.viewInsets = FakeViewPadding(bottom: typing ? 320 : 0);
      await settle(tester);
      final keys = tester.getRect(find.byType(AgentKeys)), box = tester.getRect(find.byType(TextField).last);
      expect(keys.bottom <= box.top, true);
      expect(box.bottom <= 844 - (typing ? 320 : 100), true);
      expect(tester.getRect(find.byType(TermView)).bottom <= keys.top, true);
      if (find.byType(RequestCard).evaluate().isNotEmpty) {
        expect(tester.getRect(find.byType(RequestCard)).top < keys.top, true);
      }
      await shot(tester, 'phone-agent-keys-$typing');
    }
    final sent = api.lastTerminal!.sent..clear();
    for (final key in ['Esc', 'Tab', 'Shift+Tab', '^C', 'Enter']) {
      await tester.ensureVisible(find.text(key));
      await tester.pump();
      await tester.tap(find.text(key));
      await tester.pump();
    }
    expect([for (final bytes in sent) String.fromCharCodes(bytes! as List<int>)], ['\x1b', '\t', '\x1b[Z', '\x03', '\r']);
    await finish(tester, state);
  });

  testWidgets('a phone scans from the main page and is told in place when it cannot', (tester) async {
    final (state, _) = await show(tester, _phone, (_) {});
    final device = state.device as FakeDevice..scanProblem = 'scan_failed';
    expect(tester.getRect(find.byType(ScanItem)).bottom < 844 - 100, true);
    await tester.tap(find.byType(ScanItem));
    await settle(tester);
    expect(device.scans, 1);
    expect(find.textContaining('Không mở được trình quét mã'), findsOneWidget);
    expect(find.byType(SnackBar), findsNothing);
    device.scanProblem = null;
    await tester.tap(find.text('Quét mã'));
    await settle(tester);
    expect(device.scans, 2);
    expect(find.textContaining('Không mở được trình quét mã'), findsNothing);
    await shot(tester, 'phone-pair-sheet');
    await finish(tester, state);
  });

  testWidgets('the app on Windows offers to pair a phone', (tester) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.windows;
    try {
      for (final place in ['main', 'settings-machines']) {
        final (state, _) = await show(tester, _wide, places[place]!);
        expect(find.byType(ScanItem), findsNothing);
        await tester.ensureVisible(find.text('Cho điện thoại điều khiển PC này'));
        await shot(tester, 'windows-$place-phone');
        await tester.tap(find.text('Cho điện thoại điều khiển PC này'));
        await settle(tester);
        expect(find.byType(PhoneForm), findsOneWidget);
        await shot(tester, 'windows-$place-phone-form');
        await finish(tester, state);
      }
    } finally {
      debugDefaultTargetPlatformOverride = null;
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
    expect(find.textContaining('chưa lưu'), findsOneWidget);
    await tester.tap(find.bySemanticsLabel('Quay lại'));
    await settle(tester);
    await tester.tap(find.text('Thôi'));
    await settle(tester);
    expect(nav.file, isNotNull);
    await tester.tap(find.bySemanticsLabel('Quay lại'));
    await settle(tester);
    await tester.tap(find.text('Bỏ'));
    await settle(tester);
    expect(nav.file, isNull);
    await finish(tester, state);
  });

  testWidgets('the app level shows every machine and opens the right one', (tester) async {
    final (state, nav) = await show(tester, _wide, (_) {});
    final other = Machine(id: 'b' * 32, url: 'https://second.example.ts.net', deviceId: 'd', keyId: 'k2', name: 'may-hai');
    await state.add(other);
    state.select(machine);
    await settle(tester);
    await shot(tester, 'wide-main-two');
    expect(find.text('may-hai'), findsOneWidget);
    await tester.tap(find.text('may-hai'));
    await settle(tester);
    expect(state.selected, other);
    expect(nav.section, Section.overview);
    // The same page of another machine is one press on the machine's name away.
    await nav.open(Section.files);
    await settle(tester);
    await tester.tap(find.bySemanticsLabel(RegExp('^Đang ở máy may-hai')));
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
    final (state, nav) = await show(tester, _wide, (_) {});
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
    expect(find.textContaining('app đang tự nối lại'), findsOneWidget);
    expect(find.text('Theo dõi dài hạn'), findsOneWidget);
    await shot(tester, 'wide-lost');
    state.live!.machine = null;
    state.setPrefs((_) {});
    await settle(tester);
    expect(find.textContaining('Tailscale trên thiết bị này'), findsOneWidget);
    await shot(tester, 'wide-unreached');
    await finish(tester, state);
  });

  testWidgets('a container is deleted only when stopped, by name, and says what stays', (tester) async {
    final (state, nav) = await show(tester, _wide, (n) {
      n.section = Section.docker;
      n.service = 'docker:rootless:thu-nghiem';
    });
    await tester.tap(find.bySemanticsLabel('Việc khác'));
    await settle(tester);
    await tester.tap(find.text('Xóa container'));
    await settle(tester);
    expect(find.textContaining('volume thu-data'), findsOneWidget);
    await shot(tester, 'wide-delete');
    await tester.enterText(find.byType(TextField).last, 'thu-nghiem');
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await settle(tester);
    final (_, path, body) = api.calls.singleWhere((c) => c.$1 == 'DELETE');
    expect(path, '/docker/containers/docker%3Arootless%3Athu-nghiem');
    expect(body, {'instance': 'i', 'confirm': 'thu-nghiem'});
    expect(nav.service, isNull);
    await finish(tester, state);
  });

  testWidgets('a protected project asks for its name and says why compose cannot run', (tester) async {
    final (state, _) = await show(tester, _wide, (n) => n.section = Section.docker);
    await tester.tap(find.bySemanticsLabel('Tùy chọn nhóm webshop'));
    await settle(tester);
    expect(find.textContaining('file compose khác nhau'), findsOneWidget);
    expect(find.text('Áp dụng lại file compose'), findsNothing);
    await shot(tester, 'wide-group');
    await tester.tap(find.text('Chạy lại cả nhóm'));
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
    await tester.tap(find.text('Tự bật cùng máy chủ'));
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
      expect(find.byTooltip('Có image mới'), findsOneWidget);
      await tester.tap(find.bySemanticsLabel('Kiểm tra image mới'));
      await tester.pumpAndSettle();
      expect(find.text('Kiểm tra hằng ngày'), findsOneWidget);
      Navigator.of(tester.element(find.text('Kiểm tra hằng ngày'))).pop();
      await tester.pumpAndSettle();
      await tester.tap(find.text('webshop-web').hitTestable().first);
      await tester.pumpAndSettle();
      expect(nav.service, id);
      expect(find.text('Có image mới'), findsOneWidget);
      await tester.tap(find.text('Cập nhật').hitTestable());
      await tester.pumpAndSettle();
      await tester.tap(find.text('Cập nhật').hitTestable().last);
      await tester.pumpAndSettle();
      if (find.text('Xác nhận').hitTestable().evaluate().isNotEmpty) {
        await tester.enterText(find.byType(TextField).hitTestable().last, 'webshop-web');
        await tester.pump();
        await tester.tap(find.text('Xác nhận').hitTestable());
        await tester.pumpAndSettle();
      }
      final request = api.calls.singleWhere((call) => call.$1 == 'POST' && call.$2.endsWith('/update'));
      expect((request.$3 as Json)['without_backup'], isFalse);
      expect(find.text('Container đã qua kiểm tra sức khỏe.'), findsOneWidget);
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
    await tester.tap(find.text('Volume'));
    await tester.pumpAndSettle();
    expect(find.text('thu-data'), findsOneWidget);
    expect(find.textContaining('chưa rõ dung lượng'), findsOneWidget);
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
    expect(find.textContaining('Cần cập nhật lõi'), findsOneWidget);
    expect(find.text('webshop'), findsOneWidget);
    await shot(tester, 'wide-docker-old');
    await finish(tester, state);
  });

  testWidgets('a server that keeps Docker read-only says how to allow changes', (tester) async {
    final (state, _) = await show(tester, _wide, (n) => n.section = Section.docker);
    expect(find.textContaining('chưa cho app quản lý'), findsNothing);
    (((api.answers['/docker']! as Json)['sources'] as List).first as Json)['manage'] = false;
    await tester.pump(const Duration(seconds: 5));
    await settle(tester);
    expect(find.textContaining('chưa cho app quản lý'), findsOneWidget);
    expect(find.text('Tạo mới'), findsNothing);
    await shot(tester, 'wide-docker-locked');
    await finish(tester, state);
  });

  testWidgets('an older core tells a phone too', (tester) async {
    final (state, _) = await show(tester, const Size(390, 844), (n) => n.section = Section.docker, docker: false);
    expect(find.textContaining('Cần cập nhật lõi'), findsOneWidget);
    await shot(tester, 'phone-docker-old');
    await finish(tester, state);
  });

  testWidgets('a new container sends what was typed', (tester) async {
    final (state, _) = await show(tester, _wide, (n) => n.section = Section.docker);
    await tester.tap(find.text('Tạo mới'));
    await settle(tester);
    await tester.tap(find.text('Container từ image'));
    await settle(tester);
    await shot(tester, 'wide-create');
    await tester.enterText(find.byType(TextField).at(1), 'nginx:alpine');
    await tester.enterText(find.byType(TextField).at(2), 'web');
    await tester.pump();
    await tester.ensureVisible(find.text('Tạo và chạy'));
    await tester.tap(find.text('Tạo và chạy'));
    await settle(tester);
    await shot(tester, 'wide-job');
    final (_, path, body) = api.calls.singleWhere((c) => c.$1 == 'POST');
    expect(path, '/docker/rootless/containers');
    expect(body, {'image': 'nginx:alpine', 'name': 'web', 'restart': 'unless-stopped'});
    expect(find.text('Đã xong'), findsOneWidget);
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
