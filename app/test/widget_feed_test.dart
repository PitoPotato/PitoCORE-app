import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:pitocore/core/api.dart';
import 'package:pitocore/core/widget_feed.dart';

import 'fakes.dart';

void main() {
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
