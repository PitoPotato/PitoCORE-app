import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:pitocore/core/api.dart';
import 'package:pitocore/core/app_state.dart';
import 'package:pitocore/core/live.dart';
import 'package:pitocore/screens/logs.dart';
import 'package:pitocore/ui/common.dart';
import 'package:pitocore/ui/look.dart';

import 'fakes.dart';

void main() {
  testWidgets('Beat rests while the visible window is inactive and while hidden', (tester) async {
    final binding = tester.binding;
    final app = AppState(FakeDevice(), NoFile(), '');
    binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    await tester.pumpWidget(Scope(state: app, child: const MaterialApp(home: Look(
      hue: Hue.orange, child: Beat(color: Colors.orange, child: SizedBox(width: 40, height: 40)),
    ))));
    await tester.pump(const Duration(seconds: 6));
    expect(binding.transientCallbackCount, 0);

    binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pump(const Duration(seconds: 6));
    expect(binding.transientCallbackCount, greaterThan(0));

    app.setWindowVisible(false);
    await tester.pump(const Duration(seconds: 6));
    expect(binding.transientCallbackCount, 0);
    await tester.pumpWidget(const SizedBox());
    app.dispose();
  });

  testWidgets('page load waits while hidden and refreshes once on show', (tester) async {
    final app = AppState(FakeDevice(), NoFile(), '')..setWindowVisible(false);
    final api = FakeApi(machine, app.device);
    var loads = 0;
    await tester.pumpWidget(Scope(state: app, child: MaterialApp(home: Load<Json>(
      api: api, every: const Duration(seconds: 4),
      from: (_) async { loads++; return {}; },
      builder: (_, _, _) => const SizedBox(),
    ))));
    await tester.pump(const Duration(seconds: 20));
    expect(loads, 0);
    app.setWindowVisible(true);
    await tester.pump();
    expect(loads, 1);
    await tester.pump(const Duration(seconds: 4));
    expect(loads, 2);
    app.setWindowVisible(false);
    await tester.pump(const Duration(seconds: 20));
    expect(loads, 2);
    app.setWindowVisible(true);
    await tester.pump();
    expect(loads, 3);
    await tester.pumpWidget(const SizedBox());
    api.close();
    app.dispose();
  });

  testWidgets('live logs retain their rows and resume after the last closed second', (tester) async {
    final app = AppState(FakeDevice(), NoFile(), '');
    final api = _LogsApi();
    final live = Live(api, onAlert: (_) {});
    await tester.pumpWidget(Scope(state: app, child: MaterialApp(home: Scaffold(
      body: Logs(live, service: 'systemd:user:fixture'),
    ))));
    await tester.pump();
    await tester.tap(find.text('Live'));
    await tester.pump();
    expect(api.streams, hasLength(1));
    expect(find.text('Before hiding'), findsOneWidget);
    final until = api.lastCursor;
    app.setWindowVisible(false);
    await tester.pump(const Duration(seconds: 4));
    expect(api.streams, hasLength(1));
    app.setWindowVisible(true);
    await tester.pump();
    expect(api.streams, hasLength(2));
    expect(api.streams.last, greaterThanOrEqualTo(until));
    expect(find.text('Before hiding'), findsOneWidget);
    expect(find.text('After showing'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
    live.dispose();
    app.dispose();
  });

  testWidgets('showing completed non-live logs preserves the scroll position and makes no request', (tester) async {
    final app = AppState(FakeDevice(), NoFile(), '');
    final api = _LogsApi()..rowCount = 50;
    final live = Live(api, onAlert: (_) {});
    await tester.pumpWidget(Scope(state: app, child: MaterialApp(home: Scaffold(
      body: Logs(live, service: 'systemd:user:fixture'),
    ))));
    await tester.pump();
    final scroll = tester.widget<ListView>(find.byType(ListView)).controller!;
    scroll.jumpTo(220);
    await tester.pump();
    expect(api.reads, 1);
    expect(scroll.offset, 220);

    app.setWindowVisible(false);
    await tester.pump();
    app.setWindowVisible(true);
    await tester.pump();
    expect(api.reads, 1);
    expect(scroll.offset, 220);
    await tester.pumpWidget(const SizedBox());
    live.dispose();
    app.dispose();
  });

  testWidgets('showing non-live logs retries an interrupted first load', (tester) async {
    final app = AppState(FakeDevice(), NoFile(), '');
    final firstRead = Completer<void>();
    final api = _LogsApi()..firstRead = firstRead;
    final live = Live(api, onAlert: (_) {});
    await tester.pumpWidget(Scope(state: app, child: MaterialApp(home: Scaffold(
      body: Logs(live, service: 'systemd:user:fixture'),
    ))));
    expect(api.reads, 1);
    app.setWindowVisible(false);
    await tester.pump();
    app.setWindowVisible(true);
    await tester.pump();
    expect(api.reads, 2);
    expect(find.text('Before hiding'), findsOneWidget);
    firstRead.complete();
    await tester.pump();
    expect(find.text('Before hiding'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
    live.dispose();
    app.dispose();
  });
}

class _LogsApi extends FakeApi {
  _LogsApi() : super(machine, FakeDevice());

  final streams = <int>[];
  late int lastCursor;
  var reads = 0, rowCount = 1;
  Completer<void>? firstRead;

  @override
  Future<dynamic> call(String method, String path, {Map<String, String>? query, Object? body, bool ask = true}) async {
    if (path == '/logs') {
      if (++reads == 1 && firstRead != null) await firstRead!.future;
      final end = int.parse(query!['until']!);
      return {'rows': [
        if (streams.isEmpty)
          for (var index = 0; index < rowCount; index++)
            {'id': 'systemd:user:fixture', 'time': end - rowCount + index,
              'text': rowCount == 1 ? 'Before hiding' : 'Line $index', 'level': 'other'},
      ], 'errors': <String, dynamic>{}, 'cut': false, 'dropped': 0};
    }
    return super.call(method, path, query: query, body: body, ask: ask);
  }

  @override
  Future<WebSocket> socket(String path, {Map<String, String>? query, bool ask = true}) async {
    final since = int.parse(query!['since']!);
    streams.add(since);
    lastCursor = streams.length == 1 ? since : since + 1;
    return FakeSocket(jsonEncode({
      'until': lastCursor, 'errors': {}, 'cut': false, 'dropped': 0,
      'rows': [
        if (streams.length > 1)
          {'id': 'systemd:user:fixture', 'time': since, 'text': 'After showing', 'level': 'other'},
      ],
    }));
  }
}
