part of 'live.dart';

const resources = {'temperature', 'cpu', 'ram', 'disk'};

String noticeTime(num seconds) {
  final date = DateTime.fromMillisecondsSinceEpoch((seconds * 1000).round());
  return tr('{date} at {time}', {
    'date': '${date.day}/${date.month}',
    'time': '${date.hour.toString().padLeft(2, '0')}:${date.minute.toString().padLeft(2, '0')}',
  });
}

String _category(String kind) => switch (kind) {
  'remedy_container' || 'remedy_disk' || 'remedy_failed' => 'remedies',
  'power' || 'battery_low' || 'battery_critical' || 'battery_shutdown' || 'battery_shutdown_failed' => 'power',
  'container_unhealthy' || 'container_stopped' || 'container_required' || 'docker_unavailable' => 'faults',
  'core_update' => 'updates',
  'image_update' || 'image_update_failed' => 'images',
  'backup_failed' || 'backup_overdue' => 'backups',
  'machine_started' => 'offline',
  _ when kind.startsWith('container_') => 'changes',
  _ => kind,
};

String _place(Json row) {
  final kind = row['kind'] as String;
  final target = row['target'];
  if (target is String && target.startsWith('systemd:user:')) return target;
  return switch (_category(kind)) {
    'remedies' => kind == 'remedy_disk' ? 'overview' : row['target'] as String,
    'changes' || 'faults' || 'images' =>
      kind != 'container_removed' && '${row['target']}'.startsWith('docker:') ? row['target'] as String : 'docker',
    'backups' => 'backups',
    'power' => 'battery',
    'updates' => 'updates',
    'report' => 'report',
    'test' => 'alerts',
    _ => 'overview',
  };
}

String _reading(num value) => value == value.round() ? '${value.round()}' : value.toStringAsFixed(1);

String _description(Json row, String fallback) {
  final data = row['data'] as Json? ?? const {};
  final target = '${row['target']}'.split(':').last;
  final kind = row['kind'];
  if (data case {'value': final num value, 'limit': final num limit}) {
    final fields = {'value': _reading(value), 'limit': _reading(limit), 'mount': data['mount']};
    return switch (kind) {
      'cpu' => tr('CPU {value}%, limit {limit}%', fields),
      'ram' => tr('RAM {value}%, limit {limit}%', fields),
      'temperature' => tr('Temperature {value}°C, limit {limit}°C', fields),
      'disk' when data['mount'] != null => tr('Disk {mount} at {value}%, limit {limit}%', fields),
      'disk' => tr('Disk {value}%, limit {limit}%', fields),
      'battery_critical' => tr('Battery critical at {value}%, threshold {limit}%', fields),
      'battery_low' => tr('Battery low at {value}%, threshold {limit}%', fields),
      _ => fallback,
    };
  }
  return switch (kind) {
    'remedy_failed' => tr('Automatic fixes stopped for {name}', {'name': target}),
    'remedy_container' when data['result'] == 'running' => data['fault'] == 'container_stopped'
        ? tr('{name} stopped. Started again, running.', {'name': target})
        : tr('{name} needed attention. Restarted and running.', {'name': target}),
    'remedy_container' when data['result'] == 'changed' => tr('{name} changed. Fix cancelled.', {'name': target}),
    'remedy_container' when data['result'] == 'manual' => tr('{name} was stopped on purpose.', {'name': target}),
    'remedy_container' => tr('Attempt {attempt} failed for {name}', {'attempt': data['attempt'], 'name': target}),
    'remedy_disk' => tr('Disk cleanup freed {mb} MB. Usage went from {before}% to {after}%.',
        {...data, 'mb': ((data['freed'] as num) / 1000000).toStringAsFixed(1)}),
    'power' when data['seconds'] is num && data['began'] is num && data['ended'] is num => _cut(data),
    'power' when data['began'] is num && data['percent'] is num =>
      tr('Power cut since {time}, battery {percent}%', {'time': noticeTime(data['began']), 'percent': (data['percent'] as num).round()}),
    'power' => tr('Running on battery'),
    'battery_shutdown' when data['at'] is num => tr('Shutting down at {time} to protect the machine', {'time': noticeTime(data['at'])}),
    'battery_shutdown' => tr('Shutting down soon to protect the machine'),
    'battery_shutdown_failed' => tr('The machine could not be shut down safely'),
    'docker_unavailable' => tr('Docker source {name} is unavailable', {'name': target}),
    'container_required' => tr('Required container {name} needs attention', {'name': target}),
    'container_started' => tr('{name} started', {'name': target}),
    'container_stopped_ok' => tr('{name} stopped', {'name': target}),
    'container_restarted' => tr('{name} restarted', {'name': target}),
    'container_paused' => tr('{name} paused', {'name': target}),
    'container_removed' => tr('{name} was removed', {'name': target}),
    'container_changed' => trn(
      data['count'] as int,
      '{n} container changed on {name}',
      '{n} containers changed on {name}',
      {'name': target},
    ),
    'machine_started' when data['last_sample'] is num => tr('Machine started · last sample {time}', {
      'time': noticeTime(data['last_sample']),
    }),
    'machine_started' => tr('Machine started'),
    'report' => tr('24-hour report'),
    'test' => tr('Test notification'),
    _ => fallback,
  };
}

/// A whole power cut in one line, also for a device that was offline during it.
String _cut(Json data) {
  final duration = lasted(data['seconds'] as num);
  return [
    tr('Power was out for {duration}, from {from} to {to}', {
      'duration': data['exact'] == true ? duration : tr('at most {duration}', {'duration': duration}),
      'from': noticeTime(data['began']),
      'to': noticeTime(data['ended']),
    }),
    if (data case {'start_percent': final num from, 'end_percent': final num to})
      tr('Battery {from} to {to}', {'from': '${from.round()}%', 'to': '${to.round()}%'}),
  ].join(' · ');
}

String _report(Json data) {
  String metric(String name) {
    final row = data[name] as Json?;
    return row == null ? '–' : tr('{mean} / {peak}', {'mean': _reading(row['avg']), 'peak': _reading(row['max'])});
  }

  return tr(
    'Average / peak · CPU {cpu}% · RAM {ram}% · Disk {disk}% · Temperature {temperature}°C\nAlerts {alerts} · Containers running {running}/{total}',
    {...data, for (final key in resources) key: metric(key)},
  );
}

/// One cursor per machine. Active rows that are muted can still be delivered when mute ends.
class NotificationBook {
  NotificationBook(Set<AlertKind> old, [Json? saved]) {
    if (saved != null) {
      choices.addAll((saved['choices'] as List).cast<String>());
      if (saved['remediesKnown'] != true) choices.add('remedies');
      cursor = saved['cursor'] as int?;
      open.addAll((saved['open'] as Json).cast<String, Json>());
      return;
    }
    if (old.isNotEmpty) choices.add('remedies');
    if (old.contains(AlertKind.limit)) choices.addAll({...resources, 'updates', 'power', 'report'});
    if (old.contains(AlertKind.error)) choices.addAll({'faults', 'changes', 'images', 'backups'});
    if (choices.any({...resources, 'power', 'faults'}.contains)) choices.add('recovery');
    if (old.contains(AlertKind.agent)) choices.add('agent');
    if (old.contains(AlertKind.offline)) choices.add('offline');
  }

  final choices = <String>{};
  int? cursor;
  final open = <String, Json>{};

  Json toJson() => {'choices': choices.toList(), 'cursor': cursor, 'open': open, 'remediesKnown': true};

  List<Json> apply(
    Machine machine,
    List<Json> active,
    List<Json> recent, {
    required bool muted,
    required bool complete,
    required int now,
    bool allowed = true,
  }) {
    final fresh = <Json>[], keep = <Json>[];
    final remaining = open.keys.toSet();
    final before = cursor;
    var high = before ?? 0;
    for (final row in [...active, ...recent]) {
      final number = row['id'] as int, kind = row['kind'] as String;
      if (number > high) high = number;
      final id = 'alert:$number', category = _category(kind);
      final ended = row['ended'] as num?;
      final enabled = allowed && (kind == 'test' || choices.contains(category));
      final quiet = resources.contains(kind) && (muted || row['data']?['muted'] == true);
      if (ended == null) {
        remaining.remove(id);
        if (open.containsKey(id)) {
          if (enabled) {
            keep.add({'id': id, 'keep': true});
          }
          continue;
        }
        if (!enabled || quiet) continue;
      } else {
        if (!enabled || quiet || ended < now - 86400 || before == null || number <= before || open.containsKey(id)) {
          continue;
        }
      }
      final alert = serverAlert(row, machine);
      final item = <String, dynamic>{
        'id': id,
        'title': alert.title,
        'text': alert.detail,
        'place': alert.place,
        'high': row['level'] != 'info',
        if (ended != null) 'once': true,
      };
      fresh.add(item);
      if (ended == null) open[id] = {...item, 'kind': kind};
    }
    for (final id in remaining) {
      final previous = open.remove(id)!;
      final kind = previous['kind'] as String;
      if (allowed &&
          choices.contains('recovery') &&
          choices.contains(_category(kind)) &&
          !(muted && resources.contains(kind)) &&
          !recent.any((r) => 'alert:${r['id']}' == id &&
              (r['data']?['muted'] == true || (r['ended'] as num) < now - 86400))) {
        final done = kind == 'power' ? recent.where((r) => 'alert:${r['id']}' == id && r['data']?['seconds'] is num).firstOrNull : null;
        fresh.add({
          ...previous,
          'title': done == null
              ? tr('{alert} · back to normal', {'alert': previous['title']})
              : tr('Power is back'),
          if (done != null) 'text': '${machine.name} · ${_cut(done['data'] as Json)}',
          'high': false,
          'once': true,
        });
      }
    }
    if (complete) cursor = high;
    final summaries = open.values
        .where((item) => choices.contains(_category(item['kind'])))
        .map((item) => item['summary'])
        .nonNulls
        .toSet();
    if (allowed) {
      for (final id in summaries) {
        keep.add({'id': id, 'keep': true});
      }
    }
    if (fresh.length > 5) {
      final id = 'summary:$high:${fresh.first['id']}';
      for (final row in fresh) {
        if (open[row['id']] case final item?) item['summary'] = id;
      }
      return [
        ...keep,
        {
          'id': id,
          'title': trn(fresh.length, '{n} notification', '{n} notifications'),
          'text': machine.name,
          'high': fresh.any((r) => r['high'] == true),
          'place': 'alerts',
          if (!open.values.any((item) => item['summary'] == id)) 'once': true,
        },
      ];
    }
    return [...keep, ...fresh];
  }
}
