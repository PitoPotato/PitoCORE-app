import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:pitocore/core/api.dart';
import 'package:pitocore/core/app_state.dart';
import 'package:pitocore/core/live.dart';
import 'package:pitocore/screens/backup_store.dart';
import 'package:pitocore/screens/backups.dart';
import 'package:pitocore/ui/look.dart';
import 'package:pitocore/ui/nav.dart';

import 'fakes.dart' as fixtures;

final _pc = Machine(
  id: 'b' * 32,
  url: 'https://fixture-pc.fixture-tailnet.ts.net',
  deviceId: 'fixture-device',
  keyId: 'fixture-key',
  name: 'Harbor PC',
);
const _client = 'fixture-client';
const _secret = 'synthetic-store-secret';

class StoreApi extends fixtures.FakeApi {
  StoreApi(super.machine, super.device, {this.waiting = false, this.reject = false, required this.record});

  final List<(String, String, Object?)> record;
  final bool waiting, reject;
  bool get receiver => machine == _pc;

  Json get info => {
    'version': '0.3.0',
    'platform': receiver ? 'windows' : 'linux',
    'features': receiver ? ['backup_store'] : ['backups', 'backup_store_client', 'wake'],
  };

  Json get repository => {
    'id': 'repo',
    'kind': 'pitocore',
    'location': _pc.url,
    'machine_id': _pc.id,
    'name': 'Harbor repository',
    'ready': waiting,
  };

  @override
  Future<dynamic> call(String method, String path, {Map<String, String>? query, Object? body, bool ask = true}) async {
    record.add((method, path, body));
    switch ((method, path)) {
      case ('GET', '/machine'):
        return {
          'core': info,
          if (receiver)
            'network': [
              {'wired': true, 'mac': '02:00:00:00:00:01'},
            ],
        };
      case ('GET', '/backup-store'):
        return {
          'free': 2048,
          'size': 1024,
          'clients': [
            {'id': _client, 'name': 'Orchard Server', 'last_contact': null, 'revoked': false},
          ],
        };
      case ('POST', '/backup-store/clients'):
        return {'id': _client, 'secret': _secret};
      case ('DELETE', '/backup-store/clients/$_client'):
        return null;
      case ('GET', '/backups'):
        return {
          'available': true,
          'repositories': [if (waiting) repository],
          'places': <String>[],
          'plans': [
            if (waiting) {'id': 'plan', 'name': 'Harbor backup schedule', 'repository': 'repo', 'state': 'waiting'},
          ],
        };
      case ('POST', '/backups/repositories'):
        if (reject) throw const ApiError('exists', '', 409);
        return {'repository': repository, 'password': 'synthetic-password-abcd'};
      case ('POST', '/backups/plans/plan/run'):
        return {'id': 'job'};
      case ('GET', '/jobs/job'):
        return {'state': 'done', 'output': 'Waiting for the backup PC to come online'};
      case ('POST', '/wake'):
        return null;
      default:
        return super.call(method, path, query: query, body: body, ask: ask);
    }
  }
}

Future<void> render(WidgetTester tester, StoreApi api) async {
  tester.view
    ..physicalSize = const Size(480, 1000)
    ..devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  final state = AppState(
    api.device,
    fixtures.NoFile(),
    '',
    connect: (machine, device) => StoreApi(machine, device, record: api.record),
  )..machines.addAll([fixtures.machine, _pc]);
  final live = Live(api, onAlert: (_) {})..core = CoreInfo(api.info);
  addTearDown(state.dispose);
  addTearDown(live.dispose);
  await tester.pumpWidget(
    Scope(
      state: state,
      child: MaterialApp(
        home: Scaffold(
          body: Look(hue: Hue.teal, motion: 0, child: BackupsScreen(live)),
        ),
      ),
    ),
  );
  if (api.waiting) state.liveOf(_pc);
  await tester.pumpAndSettle();
}

Future<void> tap(WidgetTester tester, String text) async {
  await tester.tap(find.text(text).hitTestable().first);
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('choose a paired PC, show free space and provision using both cores', (tester) async {
    final record = <(String, String, Object?)>[];
    final api = StoreApi(fixtures.machine, fixtures.FakeDevice(), record: record);
    await render(tester, api);
    await tap(tester, 'Choose backup destination');
    await tester.enterText(find.byType(TextField).first, 'Harbor repository');
    await tap(tester, 'Backup destination');
    await tester.tap(find.text('Choose machine').hitTestable().first);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    await tap(tester, 'Harbor PC');
    expect(find.text('2 KB free'), findsOneWidget);
    await tap(tester, 'Continue');
    expect(find.text('Save the repository password'), findsOneWidget);
    expect(find.text(_secret), findsNothing);
    final sent = record.singleWhere((call) => call.$1 == 'POST' && call.$2 == '/backups/repositories').$3 as Json;
    expect(sent, {
      'name': 'Harbor repository',
      'kind': 'pitocore',
      'location': _pc.url,
      'machine_id': _pc.id,
      'client_id': _client,
      'secret': _secret,
    });
  });

  testWidgets('a receiving-only PC exposes its store and client contact', (tester) async {
    final api = StoreApi(_pc, fixtures.FakeDevice(), record: []);
    final live = Live(StoreApi(_pc, fixtures.FakeDevice(), record: []), onAlert: (_) {})..core = CoreInfo(api.info);
    expect(sectionsOf(live), contains(Section.backups));
    live.dispose();
    await render(tester, api);
    expect(find.text('Backup storage'), findsOneWidget);
    expect(find.text('Orchard Server'), findsOneWidget);
    expect(find.text('Never connected'), findsOneWidget);
    expect(api.record.where((row) => row.$2 == '/backups'), isEmpty);
  });

  testWidgets('a waiting run offers Wake-on-LAN without reporting success', (tester) async {
    final api = StoreApi(fixtures.machine, fixtures.FakeDevice(), record: [], waiting: true);
    await render(tester, api);
    expect(find.textContaining('Waiting for the PC to turn on. Latest backup:'), findsOneWidget);
    await tap(tester, 'Back up now');
    expect(find.text('Finished'), findsNothing);
    await tap(tester, 'Wake PC');
    expect(api.record.singleWhere((row) => row.$2 == '/wake').$3, {'mac': '02:00:00:00:00:01'});
  });

  test('a rejected sender registration revokes the unused store credential', () async {
    final calls = <(String, String, Object?)>[];
    final device = fixtures.FakeDevice();
    final sender = StoreApi(fixtures.machine, device, record: calls, reject: true);
    final receiver = StoreApi(_pc, device, record: calls);
    addTearDown(sender.close);
    addTearDown(receiver.close);
    await expectLater(provisionBackupStore(sender, receiver, 'Harbor repository'), throwsA(isA<ApiError>()));
    expect((calls.last.$1, calls.last.$2), ('DELETE', '/backup-store/clients/$_client'));
    expect(calls.last.$3, {'confirm': 'homeserver · Harbor repository'});
  });
}
