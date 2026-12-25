import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pitocore/core/api.dart';
import 'package:pitocore/core/widget_feed.dart';

import 'fakes.dart';

class _HistoryApi extends FakeApi {
  _HistoryApi(super.machine, super.device);

  final queries = <Map<String, String>>[];

  @override
  Future<Json> get(String path, {Map<String, String>? query, bool ask = true}) async {
    if (path == '/machine/history') {
      expect(ask, isFalse);
      queries.add(query!);
      return jsonDecode(jsonEncode(answers[path])) as Json;
    }
    return super.get(path, query: query, ask: ask);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('only measured values and safe alert fields reach the widget', () {
    final row = widgetSnapshot(
      machine,
      10,
      {
        'ts': 100,
        'ram': {'percent': 26},
        'secret': 'fixture-secret',
        'temperature': [
          {'celsius': 43},
          {'celsius': 61},
        ],
        'disks': [
          {'mount': '/fixture', 'percent': 10},
          {'mount': '/', 'percent': 65},
        ],
      },
      [
        {'kind': 'ram', 'level': 'warning', 'id': 1},
        {
          'kind': 'disk',
          'level': 'error',
          'target': '/fixture',
          'id': 2,
          'data': {'mount': '/fixture'},
          'message': 'fixture-secret',
        },
      ],
      online: true,
    );
    expect(row['cpu'], isNull);
    expect(row['ram'], 26);
    expect(row['temperature'], 61);
    expect(row['disk'], 65);
    expect(row['alertId'], 2);
    expect(row['count'], 2);
    final text = jsonEncode(row);
    expect(text, isNot(contains(machine.url)));
    expect(text, isNot(contains('fixture')));
    expect(oldReading(row, 400000), isFalse);
    expect(oldReading(row, 400001), isTrue);
  });

  test('only three alerts, ordered by level and then most recent', () {
    Json alert(int id, String level, String kind, {String? target}) => {
      'id': id,
      'since': id,
      'level': level,
      'kind': kind,
      'target': target,
      'message': 'private server text',
    };
    final row = widgetSnapshot(machine, 0, null, [
      alert(9, 'info', 'ram'),
      alert(
        2,
        'error',
        'container_unhealthy',
        target: 'docker:local:/private/hidden',
      ),
      alert(8, 'warning', 'cpu'),
      alert(3, 'error', 'container_stopped', target: 'docker:local:web'),
      alert(1, 'warning', 'disk'),
    ]);
    final alerts = (row['alerts'] as List).cast<Json>();
    expect(alerts.map((a) => a['id']), [3, 2, 8]);
    expect(alerts.map((a) => a['level']), ['error', 'error', 'warning']);
    expect(alerts.map((a) => a['kind']), [
      'container_stopped',
      'container_unhealthy',
      'cpu',
    ]);
    expect(alerts.map((a) => a['time']), [3000, 2000, 8000]);
    expect(row['count'], 5);
    expect(row['alertId'], 3);
    expect(row['alert'], 'web stopped or keeps restarting');
    final text = jsonEncode(row);
    expect(text, isNot(contains('hidden')));
    expect(text, isNot(contains('private')));
    expect(text, isNot(contains('local')));
  });

  test(
    'history skips unused machines and shares one request in five minutes',
    () async {
      final api = _HistoryApi(machine, FakeDevice());
      api.answers['/machine/history'] = {
        'from': 0,
        'to': 3600,
        'oldest': 0,
        'samples': [
          for (var i = 0; i < 25; i++)
            {
              'ts': i * 150,
              'cpu': i == 2 ? null : {'avg': i + .6},
              'disks': {
                'root-fixture': {'avg': 70.2},
              },
              'temperature': {},
            },
        ],
      };
      var elapsed = Duration.zero;
      final history = WidgetHistory(elapsed: () => elapsed);
      expect(await history.read(api, {}), isEmpty);
      expect(api.queries, isEmpty);
      final results = await Future.wait([
        history.read(api, {'cpu'}, disk: 'root-fixture'),
        history.read(api, {'disk', 'temperature'}),
      ]);
      expect(api.queries, hasLength(1));
      final query = api.queries.single;
      expect(query['points'], '24');
      expect(int.parse(query['to']!) - int.parse(query['from']!), 3600);
      expect(results[0]['cpu'], [2, null, for (var i = 3; i < 25; i++) i + 1]);
      expect(results[1]['disk'], List.filled(24, 70));
      expect(results[1]['temperature'], List.filled(24, null));
      expect(results[1], isNot(contains('cpu')));
      elapsed = const Duration(minutes: 4, seconds: 59);
      await history.read(api, {'ram'});
      expect(api.queries, hasLength(1));
      elapsed = const Duration(minutes: 5);
      await history.read(api, {'ram'});
      expect(api.queries, hasLength(2));
    },
  );

  test(
    'picker sends the choice to Android and reads the widget settings',
    () async {
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      const channel = MethodChannel('pitocore/device');
      final calls = <MethodCall>[];
      messenger.setMockMethodCallHandler(channel, (call) async {
        calls.add(call);
        return call.method == 'widgetPreview'
            ? Uint8List.fromList([1, 2])
            : true;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      const fields = {
        'machine': 'chosen',
        'kind': 'alerts',
        'metric': 'cpu',
        'style': 'count',
      };
      final settings = WidgetSettings.fromJson({
        'id': 18,
        'size': 'wide',
        ...fields,
      });
      expect(settings.id, 18);
      expect(settings.size, 'wide');
      expect(
        await pinWidget(
          size: settings.size,
          machine: settings.machine,
          kind: settings.kind,
          style: settings.style,
        ),
        isTrue,
      );
      expect(
        await widgetPreview(
          size: settings.size,
          machine: settings.machine,
          kind: settings.kind,
          style: settings.style,
          width: 280,
          height: 100,
        ),
        [1, 2],
      );
      expect(
        await saveWidget(
          id: settings.id,
          machine: settings.machine,
          kind: settings.kind,
          style: settings.style,
        ),
        isTrue,
      );
      expect(calls.map((c) => c.method), [
        'pinWidget',
        'widgetPreview',
        'widgetSave',
      ]);
      expect(calls[0].arguments, {'size': 'wide', ...fields});
      expect(calls[1].arguments, {
        'size': 'wide',
        ...fields,
        'width': 280,
        'height': 100,
      });
      expect(calls[2].arguments, {'id': 18, ...fields});
    },
  );

  test('an alert or contact failure keeps the reading time and removal erases the row', () {
    final m = Machine(
      id: 'example',
      url: machine.url,
      deviceId: '',
      keyId: '',
      name: 'node.example.invalid',
    );
    final row = {
      ...widgetSnapshot(m, 5, {'ts': 10, 'cpu': 0}, null),
      ...widgetSnapshot(m, 5, null, [], online: false),
    };
    expect(row['time'], 10000);
    expect(row['cpu'], 0);
    expect(row['online'], false);
    expect(row['name'], isNot(m.name));
    expect(WidgetFeed.retain({m.id: row}, []), isEmpty);
  });
}
