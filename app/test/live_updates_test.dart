import 'package:flutter_test/flutter_test.dart';
import 'package:pitocore/core/live.dart';

import 'fakes.dart';

void main() {
  for (final type in ['updates', 'hello', 'reset']) {
    testWidgets('an update hint from $type waits for polling to resume', (tester) async {
      final api = _UpdateApi();
      final live = Live(api, onAlert: (_) {})..setPolling(true);
      await tester.pump();
      expect(api.checks, 1);

      live.setPolling(false);
      final frame = {'type': type, 'stream': 'same', 'data': <String, dynamic>{}};
      live.receive(frame);
      live.receive(frame);
      await tester.pump();
      expect(api.checks, 1);

      live.setPolling(true);
      await tester.pump();
      expect(api.checks, 2);
      live.setPolling(false);
      live.setPolling(true);
      await tester.pump();
      expect(api.checks, 2);
      live.dispose();
    });
  }

  for (final alerts in [true, false]) {
    testWidgets('hidden machine polling with core alerts $alerts', (tester) async {
      final api = _UpdateApi(alerts: alerts);
      final live = Live(api, onAlert: (_) {})..setHidden(true);
      live.setPolling(true);
      await tester.pump();
      expect(api.reads, 1);
      await tester.pump(const Duration(seconds: 15));
      expect(api.reads, alerts ? 1 : 2);
      if (alerts) {
        await tester.pump(const Duration(seconds: 45));
        expect(api.reads, 2);
      }
      live.setHidden(false);
      await tester.pump();
      expect(api.reads, 3);
      await tester.pump(const Duration(seconds: 15));
      expect(api.reads, 4);
      live.dispose();
    });
  }

  testWidgets('updates follow connections and change hints, with fast polling during an update', (tester) async {
    final api = _UpdateApi();
    final live = Live(api, onAlert: (_) {});
    live.setPolling(true);
    await tester.pump();
    expect(api.checks, 1);
    await tester.pump(const Duration(seconds: 15));
    expect(api.checks, 1);
    api.updating = true;
    live.receive({'type': 'updates'});
    await tester.pump();
    expect(api.checks, 2);
    await tester.pump(const Duration(seconds: 15));
    expect(api.checks, 3);
    api.updating = false;
    live.receive({'type': 'reset', 'stream': 'new', 'data': <String, dynamic>{}});
    await tester.pump();
    expect(api.checks, 4);
    await tester.pump(const Duration(seconds: 15));
    expect(api.checks, 4);
    live.dispose();
  });
}

class _UpdateApi extends FakeApi {
  _UpdateApi({this.alerts = true}) : super(machine, FakeDevice());

  final bool alerts;
  var reads = 0;
  var checks = 0;
  var updating = false;

  @override
  Future<dynamic> call(String method, String path, {Map<String, String>? query, Object? body, bool ask = true}) async {
    if (path == '/machine') {
      reads++;
      return {'core': {'version': '0.8.0', 'platform': 'linux', 'features': ['updates', if (alerts) 'alerts']}};
    }
    if (path == '/updates') {
      checks++;
      return {'core': {'state': updating ? 'updating' : 'done'}};
    }
    return super.call(method, path, query: query, body: body, ask: ask);
  }
}
