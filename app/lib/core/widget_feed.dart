import 'dart:async';
import 'dart:convert';

import 'package:flutter/services.dart';

import '../ui/chart.dart' show History;
import '../ui/look.dart';
import 'api.dart';
import 'app_state.dart';
import 'i18n.dart';
import 'live.dart';

const _channel = MethodChannel('pitocore/device');

/// The launcher's current choice when it opens the picker for an existing widget.
class WidgetSettings {
  const WidgetSettings({
    required this.id,
    required this.size,
    this.machine,
    this.kind = 'overview',
    this.metric = 'cpu',
    this.style = 'ring',
  });

  factory WidgetSettings.fromJson(Map<Object?, Object?> data) => WidgetSettings(
    id: data['id'] as int,
    size: data['size'] as String,
    machine: data['machine'] as String?,
    kind: data['kind'] as String,
    metric: data['metric'] as String,
    style: data['style'] as String,
  );

  final int id;
  final String size, kind, metric, style;
  final String? machine;
}

Future<bool> pinWidget({
  String size = 'large',
  String? machine,
  String kind = 'overview',
  String metric = 'cpu',
  String? style,
}) async =>
    await _channel.invokeMethod<bool>('pinWidget', {
      'size': size,
      'machine': machine,
      'kind': kind,
      'metric': metric,
      'style': style,
    }) ??
    false;

Future<Uint8List?> widgetPreview({
  required String size,
  String? machine,
  String kind = 'overview',
  String metric = 'cpu',
  String? style,
  required num width,
  required num height,
}) async {
  final row = await WidgetFeed._current?.preview(
    machine,
    kind,
    metric,
    style,
    width >= 250 || size == 'wide' || size == 'large',
  );
  return _channel.invokeMethod<Uint8List>('widgetPreview', {
    'size': size,
    'machine': machine,
    'kind': kind,
    'metric': metric,
    'style': style,
    'width': width.round(),
    'height': height.round(),
    'row': ?row,
  });
}

Future<bool> saveWidget({
  required int id,
  String? machine,
  String kind = 'overview',
  String metric = 'cpu',
  String? style,
}) async =>
    await _channel.invokeMethod<bool>('widgetSave', {
      'id': id,
      'machine': machine,
      'kind': kind,
      'metric': metric,
      'style': style,
    }) ??
    false;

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
  'Last hour': tr('Last hour'),
  'rtl': language == 'ar' ? '1' : '0',
};

bool oldReading(Json row, int now) =>
    row['time'] is! int || now - (row['time'] as int) > 300000;

String _label(String name) =>
    RegExp(r'^[\p{L}\p{N} _-]{1,48}$', unicode: true).hasMatch(name) &&
        !RegExp(r'[a-zA-Z0-9_-]{28}').hasMatch(name)
    ? name
    : tr('Machine');

const widgetMetrics = ['cpu', 'ram', 'disk', 'temperature'];
const _alertKinds = {
  ...widgetMetrics,
  'power',
  'battery_low',
  'battery_critical',
  'battery_shutdown',
  'battery_shutdown_failed',
  'core_update',
  'docker_unavailable',
  'container_stopped',
  'container_required',
  'container_unhealthy',
  'image_update',
  'image_update_failed',
  'backup_failed',
  'backup_overdue',
  'remedy_failed',
  'container_changed',
};

String _level(Json row) => switch (row['level']) {
  'error' => 'error',
  'warning' => 'warning',
  _ => 'info',
};

int _time(Json row) => ((row['since'] as num?) ?? 0) * 1000 ~/ 1;

List<Json> _widgetAlerts(List<Json> active, Machine machine) {
  const order = {'error': 0, 'warning': 1, 'info': 2};
  final sorted = [...active]
    ..sort((a, b) {
      final level = order[_level(a)]!.compareTo(order[_level(b)]!);
      return level != 0 ? level : _time(b).compareTo(_time(a));
    });
  return sorted.take(3).map((row) {
    final kind = _alertKinds.contains(row['kind'])
        ? row['kind'] as String
        : 'other';
    final target = row['target'];
    final parts = target is String ? target.split(':') : const <String>[];
    final name = parts.length == 3 && parts.first == 'docker'
        ? _label(parts.last)
        : tr('Machine');
    // Use a known title and a screened display name, never a server message or payload.
    final title = kind == 'container_changed'
        ? tr('Docker changes')
        : serverAlert({'kind': kind, 'target': name}, machine).title;
    return {
      'title': title,
      'time': _time(row),
      'level': _level(row),
      'kind': kind,
      'id': row['id'] is int ? row['id'] : null,
    };
  }).toList();
}

Json widgetSnapshot(
  Machine machine,
  int color,
  Json? reading,
  List<Json>? active, {
  bool? online,
}) {
  final numbers = reading == null ? null : Readings(reading);
  final alerts = active == null ? null : _widgetAlerts(active, machine);
  final top = alerts?.firstOrNull;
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
      'alert': top?['title'],
      'alertId': top?['id'],
      'alerts': alerts,
    },
  };
}

/// A single last-hour request serves all charts and previews for one machine.
class WidgetHistory {
  WidgetHistory({this.elapsed});

  final Duration Function()? elapsed;
  final _watch = Stopwatch()..start();
  final _requests = <String, (Duration, Future<Json>)>{};

  Future<Json> read(Api api, Set<String> metrics, {String? disk}) async {
    if (metrics.isEmpty) return {};
    final id = api.machine.id;
    final now = elapsed?.call() ?? _watch.elapsed;
    final previous = _requests[id];
    final request =
        previous != null && now - previous.$1 < const Duration(minutes: 5)
        ? previous.$2
        : (_requests[id] = (now, _read(api, DateTime.now(), disk))).$2;
    final data = await request;
    return {
      for (final key in metrics)
        if (data.containsKey(key)) key: data[key],
    };
  }

  Future<Json> _read(Api api, DateTime now, String? disk) async {
    final end = now.millisecondsSinceEpoch ~/ 1000;
    try {
      final data = await api.get(
        '/machine/history',
        ask: false,
        query: {'from': '${end - 3600}', 'to': '$end', 'points': '24'},
      );
      final history = History(data, disk: disk);
      final start = history.times.length > 24 ? history.times.length - 24 : 0;
      return {
        for (final (index, key) in widgetMetrics.indexed)
          key: history.series[index].points
              .skip(start)
              .map((point) => point?.round())
              .toList(),
      };
    } on ApiError {
      return {};
    }
  }
}

class WidgetFeed {
  WidgetFeed(this.app);
  static WidgetFeed? _current;
  final AppState app;
  final _history = WidgetHistory();
  final _graphs = <String, Json>{};
  Map<String, Set<String>> _metrics = {};
  final _rows = <String, Json>{};
  final _seen = <String, DateTime?>{};
  final _alerts = <String, List<Json>?>{};
  String _language = language;
  String? _sent;
  bool enabled = false, loading = false;

  static Json retain(Map<String, Json> rows, Iterable<String> ids) => {
    for (final id in ids)
      if (rows.containsKey(id)) id: rows[id],
  };

  Future<void> start() async {
    _current = this;
    enabled = await _channel.invokeMethod<bool>('hasWidgets') ?? false;
    final metrics = await _channel.invokeMapMethod<String, Object?>(
      'widgetHistory',
    );
    historyDemand(metrics);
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
    // The titles of the alerts are saved as words, so a new language writes them again.
    if (_language != language) _alerts.clear();
    _language = language;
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
      if (fresh) unawaited(_updateHistory(live));
    }
    unawaited(send());
  }

  void historyDemand(Object? demand) {
    _metrics = {
      if (demand is Map)
        for (final entry in demand.entries)
          if (entry.key is String && entry.value is List)
            entry.key as String: (entry.value as List)
                .whereType<String>()
                .toSet(),
    };
    unawaited(send());
  }

  Future<void> _updateHistory(Live live, {String? disk}) async {
    final machine = live.api.machine;
    final needed = _metrics[machine.id];
    if (needed == null || needed.isEmpty) return;
    final history = await _history.read(
      live.api,
      needed,
      disk: disk ?? live.readings?.disk?['device'] as String?,
    );
    if (!enabled || !app.hasMachine(machine)) return;
    final graphs = _graphs.putIfAbsent(machine.id, () => {});
    for (final key in needed) {
      graphs.remove(key);
    }
    graphs.addAll(history);
    await send();
  }

  Future<Json?> preview(
    String? id,
    String kind,
    String metric,
    String? style,
    bool wide,
  ) async {
    final machine = app.machineOf(id);
    if (app.disposed || machine == null || app.group.removed(machine)) {
      return null;
    }
    final live = app.liveOf(machine);
    final row = widgetSnapshot(
      machine,
      color(machine),
      live.machine,
      live.coreAlerts,
      online: live.problem != null
          ? false
          : live.seen != null
          ? true
          : null,
    );
    final needed = switch (kind) {
      'metric' when style == 'pulse' || wide => {metric},
      'overview' when style == 'pulse' =>
        widgetMetrics.where((key) => row[key] != null).take(1).toSet(),
      _ => <String>{},
    };
    if (needed.isNotEmpty) {
      row['history'] = await _history.read(
        live.api,
        needed,
        disk: live.readings?.disk?['device'] as String?,
      );
    }
    return app.hasMachine(machine) ? row : null;
  }

  Future<void> send() async {
    if (!enabled || app.disposed) return;
    final machines = app.machines.where((m) => !app.group.removed(m)).toList();
    for (final m in machines) {
      _rows[m.id] = {
        ...?_rows[m.id],
        ...widgetSnapshot(m, color(m), null, null),
        'history': {
          for (final key in _metrics[m.id] ?? const <String>{})
            if (_graphs[m.id]?[key] case final List points) key: points,
        },
      };
    }
    final rows = retain(_rows, machines.map((m) => m.id));
    _rows.removeWhere((id, _) => !rows.containsKey(id));
    _graphs.removeWhere((id, _) => !rows.containsKey(id));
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
      _graphs.clear();
      _metrics.clear();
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
          if (reading != null) {
            await _updateHistory(
              live,
              disk: Readings(reading).disk?['device'] as String?,
            );
          }
        }),
      );
    } finally {
      loading = false;
    }
  }
}
