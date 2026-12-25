import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:pitocore/core/app_state.dart';
import 'package:pitocore/core/this_pc.dart';
import 'package:pitocore/screens/pair_phone.dart';
import 'package:pitocore/ui/common.dart';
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

  List<Map<String, dynamic>> paired = [];
  final allowed = <(String, Set<String>)>[];

  @override
  Future<List<Map<String, dynamic>>?> devices() async => paired;
  @override
  Future<void> allow(String id, Set<String> permissions) async {
    allowed.add((id, {...permissions}));
    paired = [for (final d in paired) d['id'] == id ? {...d, 'permissions': permissions.toList()} : d];
  }

  bool? all;
  @override
  Future<({bool all, List<String> places})?> drives() async => switch (all) {
        null => null,
        final on => (all: on, places: [r'C:\Users\me', if (on) ...[r'C:\', r'D:\']]),
      };
  @override
  Future<void> allDrives(bool on) async => all = on;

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

class _LaterApi extends FakeApi {
  _LaterApi(super.machine, super.device);

  var signIns = 0;

  @override
  Future<void> signIn() async {
    signIns++;
    unlocked.value = false;
    permissions.value = {'view', 'agents'};
  }

  @override
  Future<void> unlock() async => unlocked.value = true;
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
                builder: (context) => TextButton(onPressed: () => sheet<void>(context, title: 'Phone', builder: (_) => const PhoneChoice()), child: const Text('Open')),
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
    expect(pc.asked.single, {'control', 'files', 'agents'});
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

  testWidgets('a paired phone can be given AI without pairing again', (tester) async {
    final pc = _FakePc([])
      ..localId = Future.value()
      ..paired = [
        {'id': 'phone', 'name': 'Pixel', 'permissions': ['view', 'control', 'files', 'terminal']},
      ];
    thisPc = () => pc;
    addTearDown(() => thisPc = ThisPc.new);
    tester.view
      ..physicalSize = const Size(460, 1400)
      ..devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final app = AppState(FakeDevice(), NoFile(), '', connect: FakeApi.new)..setActive(false);
    await tester.pumpWidget(Scope(
      state: app,
      child: MaterialApp(
        theme: theme(Hue.orange),
        home: Scaffold(
          body: Builder(builder: (context) => TextButton(onPressed: () => sheet<void>(context, title: 'Phone', builder: (_) => const PhoneChoice()), child: const Text('Open'))),
        ),
      ),
    ));
    await tester.tap(find.text('Open'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Pixel'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('AI').last);
    await tester.pumpAndSettle();
    expect(pc.allowed, isEmpty);
    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();
    expect(pc.allowed.single.$1, 'phone');
    expect(pc.allowed.single.$2, {'view', 'control', 'files', 'terminal', 'agents'});
    await tester.pumpWidget(const SizedBox());
    app.dispose();
  });

  testWidgets('a permission granted later is found by trying again', (tester) async {
    final api = _LaterApi(machine, FakeDevice())..permissions.value = {'view'};
    await tester.pumpWidget(MaterialApp(
      theme: theme(Hue.orange),
      home: Scaffold(body: Gate(api: api, permission: 'agents', builder: (_) => const Text('Inside'))),
    ));
    await tester.pumpAndSettle();
    expect(find.text('Inside'), findsNothing);
    await _press(tester, 'Try again');
    await tester.pumpAndSettle();
    if (find.text('Unlock').evaluate().isNotEmpty) await _press(tester, 'Unlock');
    await tester.pumpAndSettle();
    expect(api.signIns, 1);
    expect(find.text('Inside'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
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

  testWidgets('every drive is a choice made on the PC', (tester) async {
    final pc = _FakePc([])
      ..localId = Future.value()
      ..all = false;
    thisPc = () => pc;
    addTearDown(() => thisPc = ThisPc.new);
    tester.view
      ..physicalSize = const Size(460, 1400)
      ..devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final app = AppState(FakeDevice(), NoFile(), '', connect: FakeApi.new)..setActive(false);
    await tester.pumpWidget(Scope(
      state: app,
      child: MaterialApp(
        theme: theme(Hue.orange),
        home: Scaffold(
          body: Builder(builder: (context) => TextButton(onPressed: () => sheet<void>(context, title: 'Phone', builder: (_) => const PhoneChoice()), child: const Text('Open'))),
        ),
      ),
    ));
    await tester.tap(find.text('Open'));
    await tester.pumpAndSettle();
    expect(find.textContaining('only open your user folder'), findsOneWidget);
    await tester.ensureVisible(find.text('All drives'));
    await tester.tap(find.text('All drives'));
    await tester.pumpAndSettle();
    expect(pc.all, isTrue);
    expect(find.textContaining(r'D:\'), findsOneWidget);
  });
}
