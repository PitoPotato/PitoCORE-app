import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:pitocore/core/api.dart';
import 'package:pitocore/core/live.dart';
import 'package:pitocore/screens/backups.dart';
import 'package:pitocore/screens/docker_updates.dart';
import 'package:pitocore/ui/look.dart';
import 'package:pitocore/ui/nav.dart';

import 'fakes.dart' as fixtures;

const _container = 'docker:local:db';
const _snapshot = 'eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee';

class UpgradeApi extends fixtures.FakeApi {
  UpgradeApi() : super(fixtures.machine, fixtures.FakeDevice());

  final repo = <String, dynamic>{
    'id': 'repo',
    'name': 'Harbor repository',
    'kind': 'folder',
    'location': '/kho',
    'ready': true,
    'same_disk': true,
  };
  final plans = <Json>[];
  var available = true, repositoryAdded = false, imageMode = 'daily', jobState = 'done';
  var cancelled = false;
  num? lastBackup;

  @override
  Future<dynamic> call(String method, String path, {Map<String, String>? query, Object? body, bool ask = true}) async {
    calls.add((method, path, body));
    switch ((method, path)) {
      case ('GET', '/backups'):
        return {
          'available': available,
          'repositories': [if (repositoryAdded) repo],
          'plans': plans,
          'places': ['/data'],
        };
      case ('POST', '/backups/repositories'):
        repositoryAdded = true;
        repo['ready'] = false;
        return {'repository': repo, 'password': 'synthetic-pass-abcd'};
      case ('POST', '/backups/repositories/repo/confirm'):
        if ((body as Json)['last4'] != 'abcd') throw const ApiError('confirm_password');
        repo['ready'] = true;
        return repo;
      case ('GET', '/files/list'):
        return {'path': query!['path'], 'parent': null, 'entries': <Json>[]};
      case ('POST', '/backups/plans'):
        final plan = <String, dynamic>{...(body as Json), 'id': 'plan', 'size': 42, 'next': 1800000000};
        plans.add(plan);
        return plan;
      case ('POST', '/backups/plans/plan/run'):
        return {'id': 'backup'};
      case ('POST', '/backups/plans/plan/cancel'):
        jobState = 'done';
        cancelled = true;
        return null;
      case ('GET', '/jobs/backup'):
        return {
          'id': 'backup',
          'state': jobState,
          'output': cancelled ? 'The job was cancelled' : 'Saving folders',
        };
      case ('GET', '/backups/repositories/repo/snapshots'):
        return {
          'snapshots': [
            {
              'id': _snapshot,
              'time': '2026-09-01T04:00:00Z',
              'paths': ['/postgresql.sql'],
              'archive': 'postgresql.sql',
            },
          ],
        };
      case ('GET', '/backups/repositories/repo/snapshots/$_snapshot/files'):
        return {
          'files': [
            if (query?['path'] == '/')
              {'name': 'demo', 'path': '/demo', 'type': 'dir'}
            else
              {'name': 'postgresql.sql', 'path': '/demo/postgresql.sql', 'type': 'file', 'size': 20},
          ],
        };
      case ('POST', '/backups/repositories/repo/snapshots/$_snapshot/restore'):
        return {'id': 'restore'};
      case ('GET', '/jobs/restore'):
        return {'id': 'restore', 'state': 'done', 'output': 'Restoring files to a new folder\n/data/restore-eeeeeeee'};
      case ('GET', '/docker/updates'):
        return {
          'mode': imageMode,
          'checked': 1800000000,
          'containers': [
            {
              'id': _container,
              'state': 'available',
              'can_update': true,
              'database': 'postgresql',
              'last_backup': lastBackup,
            },
          ],
        };
      case ('PUT', '/docker/updates/settings'):
        imageMode = (body as Json)['mode'] as String;
        return null;
      case ('POST', '/docker/updates/check'):
        return {'id': 'check'};
      case ('POST', '/docker/containers/docker%3Alocal%3Adb/update'):
        return {'id': 'update'};
      case ('GET', '/docker/jobs/check'):
        return {'id': 'check', 'state': 'done', 'output': 'Image check finished'};
      case ('GET', '/docker/jobs/update'):
        return {
          'id': 'update',
          'state': 'failed',
          'output': 'Checking the new container\nRestoring the previous image\nThe previous image is running again. The container passed its health check.',
        };
      default:
        return super.call(method, path, query: query, body: body, ask: ask);
    }
  }
}

Live _live(UpgradeApi api, {bool supported = true}) => Live(api, onAlert: (_) {})
  ..core = supported
      ? CoreInfo({
          'version': '0.3.0',
          'platform': 'linux',
          'features': ['docker', 'backups', 'image_updates'],
        })
      : null
  ..services = [
    {'id': _container, 'name': 'db', 'kind': 'docker', 'source': 'local'},
  ];

Future<void> _page(WidgetTester tester, Widget widget) async {
  tester.view
    ..physicalSize = const Size(390, 844)
    ..devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(
    MaterialApp(
      home: Scaffold(
        body: Look(hue: Hue.teal, motion: 0, child: widget),
      ),
    ),
  );
  await tester.pump();
}

Future<void> _tap(WidgetTester tester, String text) async {
  final target = find.text(text).hitTestable();
  await tester.tap(target.first);
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('old Core hides both additions and makes no upgrade calls', (tester) async {
    final api = UpgradeApi(), live = _live(UpgradeApi(), supported: false);
    final updates = DockerImageUpdates(live);
    addTearDown(updates.dispose);
    addTearDown(live.dispose);
    expect(sectionsOf(live), isNot(contains(Section.backups)));
    final supported = _live(api);
    addTearDown(supported.dispose);
    expect(sectionsOf(supported), contains(Section.backups));

    await updates.refresh();
    await _page(
      tester,
      Column(children: [BackupsScreen(live), DockerUpdateControls(updates), DockerUpdateMark(updates, _container)]),
    );
    expect(find.text('Backups'), findsNothing);
    expect(live.api is UpgradeApi && (live.api as UpgradeApi).calls.isEmpty, isTrue);
  });

  testWidgets('Docker shows a marker, settings, a protected database warning and translated rollback steps', (
    tester,
  ) async {
    final api = UpgradeApi();
    final targetLive = _live(api);
    final updates = DockerImageUpdates(targetLive);
    addTearDown(targetLive.dispose);
    addTearDown(updates.dispose);
    await updates.refresh();
    await _page(
      tester,
      Column(
        children: [
          DockerUpdateControls(updates),
          DockerUpdateMark(updates, _container),
          DockerContainerUpdate(updates, const {
            'id': _container,
            'name': 'db',
            'instance': 'fixture-instance',
            'protected': true,
          }),
        ],
      ),
    );
    expect(find.byTooltip('New image available'), findsOneWidget);
    await tester.tap(find.bySemanticsLabel('Check for image updates'));
    await tester.pumpAndSettle();
    await _tap(tester, 'Check daily');
    expect(api.imageMode, 'off');
    await _tap(tester, 'Check now');
    expect(find.text('Finished'), findsOneWidget);
    await _tap(tester, 'Close');
    Navigator.of(tester.element(find.text('Check daily'))).pop();
    await tester.pumpAndSettle();
    await _tap(tester, 'Update');
    expect(find.text('Back up first'), findsOneWidget);
    expect(find.textContaining('prevent the old database from opening'), findsOneWidget);
    await _tap(tester, 'Update without a recent backup');
    await tester.enterText(find.byType(TextField), 'db');
    await tester.pump();
    await _tap(tester, 'Confirm');
    final posted = api.calls.singleWhere((call) => call.$1 == 'POST' && call.$2.endsWith('/update'));
    expect(posted.$3, {'instance': 'fixture-instance', 'confirm': 'db', 'without_backup': true});
    expect(find.textContaining('The previous image is running again'), findsOneWidget);
  });

  testWidgets('empty Backups guides repository, password and folder selection', (tester) async {
    final api = UpgradeApi();
    final targetLive = _live(api);
    addTearDown(targetLive.dispose);
    await _page(tester, BackupsScreen(targetLive, initialContainer: _container));
    expect(find.text('Set up backups'), findsOneWidget);
    await _tap(tester, 'Choose backup destination');
    await tester.enterText(find.byType(TextField).at(0), 'Harbor repository');
    await tester.enterText(find.byType(TextField).at(1), '/kho');
    await tester.pump();
    await _tap(tester, 'Continue');
    expect(find.textContaining('password manager'), findsOneWidget);
    expect(find.textContaining('share a disk'), findsWidgets);
    await tester.enterText(find.byType(TextField).hitTestable().last, 'abcd');
    await tester.pump();
    await _tap(tester, 'Confirm password');
    await _tap(tester, 'Choose what to back up');
    expect(find.text('db · local'), findsOneWidget);
    await _tap(tester, 'Choose folder');
    await _tap(tester, '/data');
    await _tap(tester, 'Choose this folder');
    await tester.ensureVisible(find.text('Save schedule'));
    await _tap(tester, 'Save schedule');
    final plan = api.plans.single;
    expect(plan['folders'], ['/data']);
    expect(plan['containers'], [_container]);
    expect(plan['retention'], {'daily': 7, 'weekly': 4, 'monthly': 6});
    expect(find.textContaining('42 B'), findsOneWidget);
  });

  testWidgets('Backups shows progress and cancels a running plan', (tester) async {
    final api = UpgradeApi()
      ..repositoryAdded = true
      ..jobState = 'running'
      ..plans.add({'id': 'plan', 'name': 'Orchard data backup', 'repository': 'repo', 'containers': []});
    final live = _live(api);
    addTearDown(live.dispose);
    await _page(tester, BackupsScreen(live));
    await _tap(tester, 'Back up now');
    expect(find.text('Saving folders'), findsOneWidget);
    await _tap(tester, 'Stop backup');
    await _tap(tester, 'Stop backup');
    await tester.pump(const Duration(seconds: 1));
    await tester.pumpAndSettle();
    expect(api.calls.any((call) => call.$2 == '/backups/plans/plan/cancel'), isTrue);
    expect(find.text('Job stopped'), findsOneWidget);
  });

  testWidgets('Backups browses files and restores into a new location', (tester) async {
    final api = UpgradeApi()..repositoryAdded = true;
    final live = _live(api);
    addTearDown(live.dispose);
    await _page(tester, BackupsScreen(live));
    await _tap(tester, 'Harbor repository');
    await _tap(tester, 'PostgreSQL export');
    await _tap(tester, 'demo');
    expect(find.text('postgresql.sql'), findsOneWidget);
    expect(find.textContaining('psql -X'), findsOneWidget);
    await _tap(tester, 'Restore snapshot');
    await _tap(tester, '/data');
    await _tap(tester, 'Choose this folder');
    await _tap(tester, 'Restore');
    expect(find.text('/data/restore-eeeeeeee'), findsOneWidget);
    final posted = api.calls.singleWhere((call) => call.$1 == 'POST' && call.$2.endsWith('/restore'));
    expect(posted.$3, {'folder': '/data'});
  });
}
