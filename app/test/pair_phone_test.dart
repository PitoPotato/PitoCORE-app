import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:pitocore/core/app_state.dart';
import 'package:pitocore/core/this_pc.dart';
import 'package:pitocore/screens/pair_phone.dart';
import 'package:pitocore/ui/glass.dart';

import 'fakes.dart';

class _FakePc extends ThisPc {
  _FakePc(this.first);

  /// Why the first tries fail.
  final List<PairProblem> first;
  final asked = <Set<String>>[], answers = <bool>[], done = <String>[];
  StreamController<PairStep> steps = StreamController();
  var closed = false;
  Future<String?>? localId;

  @override
  Future<String?> machineId() async => await localId;

  @override
  bool get canInstall => true;

  @override
  Stream<PairStep> pair(Set<String> permissions) {
    asked.add({...permissions});
    if (first.isNotEmpty) return Stream.value(PairFailed(first.removeAt(0)));
    return (steps = StreamController()).stream;
  }

  @override
  void answer(bool yes) => answers.add(yes);
  @override
  void close() => closed = true;
  @override
  Future<void> start() async => done.add('start');
  @override
  Future<void> install() async => done.add('install');
  @override
  Future<void> update() async => done.add('update');
}

Future<_FakePc> _open(WidgetTester tester, [List<PairProblem> first = const []]) async {
  final pc = _FakePc([...first]);
  thisPc = () => pc;
  addTearDown(() => thisPc = ThisPc.new);
  tester.view
    ..physicalSize = const Size(460, 900)
    ..devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(
    MaterialApp(
      theme: theme(Hue.orange),
      home: const Scaffold(body: SingleChildScrollView(child: PhoneForm())),
    ),
  );
  await tester.pump();
  return pc;
}

Future<void> _press(WidgetTester tester, String text) async {
  await tester.tap(find.text(text));
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 50));
}

void main() {
  for (final matches in [true, false]) {
    testWidgets('the PC shortcut checks the local id inside its page (match: $matches)', (tester) async {
      final id = Completer<String?>();
      thisPc = () => _FakePc([])..localId = id.future;
      addTearDown(() => thisPc = ThisPc.new);
      final app = AppState(
        FakeDevice(),
        NoFile(),
        '',
        connect: (machine, device) => FakeApi(machine, device)..answers['/group'] = {'statements': [], 'devices': []},
      );
      app.setActive(false);
      app.machines.add(machine);
      await tester.pumpWidget(
        Scope(
          state: app,
          child: MaterialApp(
            theme: theme(Hue.orange),
            home: Scaffold(
              body: Builder(
                builder: (context) => TextButton(onPressed: () => pairPhone(context), child: const Text('Open')),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('Open'));
      await tester.pumpAndSettle();
      expect(find.text('Checking the core on this PC…'), findsOneWidget);
      id.complete(matches ? machine.id : 'b' * 32);
      await tester.pumpAndSettle();
      expect(find.text('This PC only'), matches ? findsOneWidget : findsNothing);
      expect(find.byType(PhoneForm), matches ? findsNothing : findsOneWidget);
      await tester.pumpWidget(const SizedBox());
      app.dispose();
    });
  }
  test('lines of the core are read and others ignored', () {
    expect(ThisPc.parse('{"link": "pitocore://pair?x", "seconds": 300, "qr": ["10", "01"]}'), isA<PairShown>());
    expect((ThisPc.parse('{"name": "Phone", "code": "123456"}')! as PairClaimed).code, '123456');
    expect(ThisPc.parse('{"paired": true}'), isA<PairDone>());
    expect((ThisPc.parse('{"problem": "stopped"}')! as PairFailed).reason, PairProblem.stopped);
    for (final line in ['', 'warning', '[]', '{"paired": false}', '{"link": 1}']) {
      expect(ThisPc.parse(line), null);
    }
  });

  testWidgets('a phone is paired with the chosen permissions after its code is compared', (tester) async {
    final pc = await _open(tester);
    await _press(tester, 'Terminal');
    await _press(tester, 'Show QR code');
    expect(pc.asked.single, {'control', 'files'});
    pc.steps.add(PairShown('pitocore://pair?x', const ['101', '010', '101']));
    await tester.pump();
    await tester.pump();
    expect(find.byType(QrCode), findsOneWidget);
    pc.steps.add(PairClaimed('Pixel', '123456'));
    await tester.pump();
    await tester.pump();
    expect(find.text('123 456'), findsOneWidget);
    expect(pc.answers, isEmpty);
    await _press(tester, 'They match, pair');
    expect(pc.answers, [true]);
    pc.steps.add(PairDone());
    await tester.pump();
    await tester.pump();
    expect(find.text('Paired'), findsOneWidget);
  });

  testWidgets('a different code is refused and closing ends the pairing', (tester) async {
    final pc = await _open(tester);
    await _press(tester, 'Show QR code');
    pc.steps.add(PairClaimed('Pixel', '123456'));
    await tester.pump();
    await tester.pump();
    await _press(tester, 'They differ, deny');
    expect(pc.answers, [false]);
    expect(find.text('Show QR code'), findsOneWidget);
    pc.closed = false;
    await tester.pumpWidget(const SizedBox());
    expect(pc.closed, true);
  });

  for (final (problem, button, work) in [
    (PairProblem.missing, 'Install core', 'install'),
    (PairProblem.old, 'Update core', 'update'),
    (PairProblem.stopped, 'Start core', 'start'),
  ]) {
    testWidgets('a core that is ${problem.name} is dealt with in place', (tester) async {
      // Just after the work the core may still be waking up.
      final pc = await _open(tester, [problem, PairProblem.stopped]);
      await _press(tester, 'Show QR code');
      expect(pc.done, isEmpty);
      await _press(tester, button);
      expect(pc.done, [work]);
      await tester.pump(const Duration(seconds: 1));
      await tester.pump();
      await tester.pump();
      expect(pc.asked.length, 3);
      pc.steps.add(PairShown('pitocore://pair?x', const ['1']));
      await tester.pump();
      await tester.pump();
      expect(find.byType(QrCode), findsOneWidget);
    });
  }
}
