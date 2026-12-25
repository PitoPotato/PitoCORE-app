import 'dart:async';
import 'dart:convert';

import 'package:flutter/services.dart';

import '../ui/look.dart';
import 'api.dart';
import 'app_state.dart';
import 'i18n.dart';
import 'live.dart';

const _channel = MethodChannel('pitocore/device');

Future<bool> pinWidget() async =>
    await _channel.invokeMethod<bool>('pinWidget') ?? false;

Map<String, String> widgetWords() => {
  'CPU': tr('CPU'),
  'RAM': tr('RAM'),
  'Disk': tr('Disk'),
  'Temperature': tr('Temperature'),
  'No contact': tr('No contact'),
  'Machine removed': tr('Machine removed'),
  'Choose a machine': tr('Choose a machine'),
  'Refresh': tr('Refresh'),
  'Refreshing…': tr('Refreshing…'),
  'Old reading': tr('Old reading'),
  'No alerts': tr('No alerts'),
  'Alerts': tr('Alerts'),
  'Open PitoCORE to pair a machine': tr('Open PitoCORE to pair a machine'),
  'rtl': language == 'ar' ? '1' : '0',
};

bool oldReading(Json row, int now) =>
    row['time'] is! int || now - (row['time'] as int) > 300000;

String _label(String name) =>
    RegExp(r'^[\p{L}\p{N} _-]{1,48}$', unicode: true).hasMatch(name) &&
        !RegExp(r'[a-zA-Z0-9_-]{28}').hasMatch(name)
    ? name
    : tr('Machine');

Json widgetSnapshot(
  Machine machine,
  int color,
  Json? reading,
  List<Json>? active, {
  bool? online,
}) {
  final numbers = reading == null ? null : Readings(reading);
  final top =
      active?.where((a) => a['level'] == 'error').firstOrNull ??
      active?.where((a) => a['level'] == 'warning').firstOrNull ??
      active?.firstOrNull;
  final kind = top?['kind'];
  // Never forward a server message, a mount, a URL, or a raw alert payload.
  final target = _label('${top?['target']}'.split(':').last);
  final title = top == null
      ? null
      : kind == 'container_changed'
      ? tr('Docker changes')
      : serverAlert({
          'kind': kind,
          'target': target,
          'data': <String, dynamic>{},
        }, machine).title;
  return {
    'name': _label(machine.name),
    'color': color,
    'online': ?online,
    if (numbers != null) ...{
      'time': ((reading!['ts'] as num?) ?? 0) * 1000 ~/ 1,
      'cpu': numbers.cpu?.round(),
      'ram': numbers.ram?.round(),
      'disk': numbers.diskPercent?.round(),
      'temperature': numbers.temperature?.round(),
    },
    if (active != null) ...{
      'count': active.length,
      'alert': title,
      'alertId': top?['id'] is int ? top!['id'] : null,
    },
  };
}

class WidgetFeed {
  WidgetFeed(this.app);
  final AppState app;
  final _rows = <String, Json>{};
  final _seen = <String, DateTime?>{};
  final _alerts = <String, List<Json>?>{};
  String? _sent;
  bool enabled = false, loading = false;

  static Json retain(Map<String, Json> rows, Iterable<String> ids) => {
    for (final id in ids)
      if (rows.containsKey(id)) id: rows[id],
  };

  Future<void> start() async {
    enabled = await _channel.invokeMethod<bool>('hasWidgets') ?? false;
    app.addListener(changed);
    changed();
  }

  int color(Machine m) =>
      (Hue.named(m.color) ??
              Hue.values[(5 + 3 * app.machines.indexOf(m)) % Hue.values.length])
          .light
          .toARGB32();

  void changed() {
    if (!enabled || app.disposed) return;
    for (final live in app.known) {
      final m = live.api.machine;
      if (!app.hasMachine(m)) continue;
      final fresh = _seen[m.id] != live.seen;
      final alerts = _alerts[m.id] != live.coreAlerts;
      _seen[m.id] = live.seen;
      _alerts[m.id] = live.coreAlerts;
      _rows[m.id] = {
        ...?_rows[m.id],
        ...widgetSnapshot(
          m,
          color(m),
          fresh ? live.machine : null,
          alerts ? live.coreAlerts : null,
          online: live.problem != null
              ? false
              : fresh
              ? true
              : null,
        ),
      };
    }
    unawaited(send());
  }

  Future<void> send() async {
    if (!enabled || app.disposed) return;
    final machines = app.machines.where((m) => !app.group.removed(m)).toList();
    for (final m in machines) {
      _rows[m.id] = {
        ...?_rows[m.id],
        ...widgetSnapshot(m, color(m), null, null),
      };
    }
    final rows = retain(_rows, machines.map((m) => m.id));
    _rows.removeWhere((id, _) => !rows.containsKey(id));
    final text = jsonEncode(rows);
    if (_sent == text) return;
    _sent = text;
    try {
      await _channel.invokeMethod<void>('widgetData', text);
    } on PlatformException {
      _sent = null;
    }
  }

  Future<void> refresh(
    bool on, {
    required bool active,
    required bool force,
  }) async {
    enabled = on;
    if (!on) {
      _rows.clear();
      _seen.clear();
      _alerts.clear();
      _sent = null;
      return;
    }
    changed();
    if (loading || active && !force) return;
    loading = true;
    try {
      await Future.wait(
        [...app.machines].where((m) => !app.group.removed(m)).map((m) async {
          final live = app.liveOf(m);
          Json? reading;
          List<Json>? alerts;
          try {
            reading = await live.api.get('/machine', ask: false);
            if (!app.background &&
                !active &&
                reading['core']?['features']?.contains('alerts') == true) {
              final result = await live.api.get('/alerts', ask: false);
              alerts = (result['active'] as List).cast<Json>();
            }
          } on ApiError {
            // Preserve the previous values and time when contact fails.
          }
          if (!enabled || !app.hasMachine(m)) return;
          _rows[m.id] = {
            ...?_rows[m.id],
            ...widgetSnapshot(
              m,
              color(m),
              reading,
              alerts,
              online: reading != null,
            ),
          };
          await send();
        }),
      );
    } finally {
      loading = false;
    }
  }
}
