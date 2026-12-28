import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';

import '../ui/words.dart';
import 'api.dart';
import 'i18n.dart';
import 'updates.dart';

part 'notifications.dart';

enum AlertKind { agent, error, limit, offline }

class Alert {
  Alert(this.kind, this.title, this.detail, this.at, {this.seen = false, this.machine, this.id, this.place, this.resource, this.fix, this.fixed});

  factory Alert.fromJson(Json json) => Alert(AlertKind.values.byName(json['kind'] as String), json['title'] as String,
      json['detail'] as String, DateTime.fromMillisecondsSinceEpoch(json['at'] as int),
      seen: json['seen'] as bool, machine: json['machine'] as String?, id: json['id'] as String?, place: json['place'] as String?,
      fix: json['fix'] as String?, fixed: json['fixed'] as String?);

  final AlertKind kind;
  final String title;
  final String detail;
  final DateTime at;
  bool seen;

  /// The id of the machine it came from.
  final String? machine;
  final String? id;
  final String? place;
  final String? resource;
  final String? fix, fixed;

  Json toJson() =>
      {'kind': kind.name, 'title': title, 'detail': detail, 'at': at.millisecondsSinceEpoch, 'seen': seen, 'machine': machine,
        'id': ?id, 'place': ?place, 'fix': ?fix, 'fixed': ?fixed};
}

Alert serverAlert(Json row, Machine machine) {
  final target = row['target'] as String? ?? '';
  final (kind, title) = switch (row['kind']) {
    'power' || 'battery_low' || 'battery_critical' || 'battery_shutdown' || 'battery_shutdown_failed' || 'report' || 'test' || 'machine_started' => (AlertKind.limit, ''),
    'container_stopped' => (AlertKind.error, tr('{name} stopped or keeps restarting', {'name': target.split(':').last})),
    'container_unhealthy' => (AlertKind.error, tr('{name} failed its health check', {'name': target.split(':').last})),
    'disk' => (AlertKind.limit, tr('Disk usage above the limit')),
    'cpu' => (AlertKind.limit, tr('CPU usage above the limit')),
    'ram' => (AlertKind.limit, tr('RAM usage above the limit')),
    'temperature' => (AlertKind.limit, tr('Temperature above the limit')),
    'core_update' => (AlertKind.limit, tr('Core update available')),
    'image_update' => (AlertKind.error, tr('Image update available')),
    'image_update_failed' => (AlertKind.error, tr('Image update failed')),
    'backup_failed' => (AlertKind.error, tr('Backup failed')),
    'backup_overdue' => (AlertKind.error, tr('Backup overdue')),
    _ => (AlertKind.error, tr('New alert')),
  };
  final detail = switch ((row['kind'], row['data'])) {
    ('report', final Json data) => tr('{machine} · {report}', {'machine': machine.name, 'report': _report(data)}),
    ('core_update', {'version': final String version}) => '${machine.name} · $version',
    _ => machine.name,
  };
  final ended = row['ended'] as num?;
  final description = ended != null && ended != row['since']
      ? tr('{detail} · ended {time}', {'detail': detail, 'time': noticeTime(ended)}) : detail;
  return Alert(kind, _description(row, title), description,
      DateTime.fromMillisecondsSinceEpoch(((row['since'] as num?) ?? 0) * 1000 ~/ 1),
      fix: switch (row['kind']) {
        'container_stopped' || 'container_unhealthy' || 'container_required' => target,
        'disk' => 'disk',
        _ => null,
      },
      fixed: row['kind'] == 'remedy_container' && row['data']?['result'] == 'running' && row['data']?['alert'] != null
          ? 'alert:${row['data']['alert']}' : null,
      machine: machine.id, id: 'alert:${row['id']}', place: _place(row));
}

Map<String, Object?> requestNotification(Json notice, Machine machine, {required bool deny}) => {
  'id': 'request:${notice['id']}',
  'request': notice['id'],
  'deny': deny,
  'title': tr('{name} is waiting for you', {'name': agentName(notice['agent'])}),
  'text': notice['kind'] == 'question' ? tr('Question needs an answer') : tr('Permission requested'),
  'public': '${machine.name} · ${agentName(notice['agent'])}',
};

String agentName(Object? agent) => agent == 'claude' ? 'Claude' : 'Codex';

bool waiting(Object? state) => state == 'waiting_permission' || state == 'waiting_answer';

/// The numbers the bars show. A missing reading stays null and is never drawn as zero.
class Readings {
  Readings(Json machine)
      : cpu = _number(machine['cpu']),
        ram = _number((machine['ram'] as Json?)?['percent']),
        disk = _mainDisk(machine),
        temperature = _hottest(machine['temperature'] as List?);

  final double? cpu;
  final double? ram;
  final Json? disk;
  final double? temperature;

  double? get diskPercent => _number(disk?['percent']);

  static double? _number(Object? value) => value is num ? value.toDouble() : null;

  static Json? _mainDisk(Json machine) {
    final disks = (machine['disks'] as List? ?? const []).cast<Json>();
    if ((machine['core'] as Json?)?['platform'] == 'windows') {
      return disks.where((d) => '${d['device']}'.toUpperCase() == 'C:').firstOrNull ?? disks.firstOrNull;
    }
    return disks.where((d) => d['mount'] == '/').firstOrNull ?? disks.firstOrNull;
  }

  static double? _hottest(List? readings) {
    final values = (readings ?? const []).cast<Json>().map((r) => _number(r['celsius'])).nonNulls;
    return values.isEmpty ? null : values.reduce((a, b) => a > b ? a : b);
  }
}

class CoreInfo {
  CoreInfo(Json data)
      : version = data['version'] as String,
        platform = data['platform'] as String,
        features = List<String>.unmodifiable(data['features'] as List);

  final String version;
  final String platform;
  final List<String> features;

  bool has(String feature) => features.contains(feature);
}

/// Everything on screen about one server, kept fresh by polling and by its event stream.
class Live extends ChangeNotifier {
  Live(this.api, {required this.onAlert, this.onNotifications, this.onConnected, this.onUnlock, this.onSignInFailed}) {
    api.unlocked.addListener(_accessChanged);
  }

  final Api api;
  final void Function(Alert alert) onAlert;
  final void Function(Live live)? onNotifications;
  final void Function(bool fresh)? onConnected;
  final void Function()? onUnlock, onSignInFailed;

  Json? machine;
  CoreInfo? core;
  bool get windows => core?.platform == 'windows';
  bool get terminalWindows => core?.has('terminal_windows') ?? true;
  Json? updates;
  List<Json>? coreAlerts;
  List<Json> recentAlerts = const [];
  num? muteUntil;
  int? latestEnded;
  bool caughtUp = false;
  bool _fetching = false, _againAlerts = false;
  bool get fetchingEvents => _fetching && _hasEvents;
  bool _hasEvents = false;
  bool noticesKnown = false;
  bool get hasCoreAlerts => coreAlerts != null || core?.has('alerts') == true;
  List<Json> services = const [];
  List<Json> get containers => [for (final s in services) if (s['kind'] == 'docker') s];
  List<Json> get units => [for (final s in services) if (s['kind'] != 'docker') s];
  List<Json> serviceErrors = const [];
  List<Json> sessions = const [];
  List<Json> agents = const [];
  List<Json> codex = const [];
  String? visibleThread;
  final drafts = <String, String>{};
  final attachments = <String, List<String>>{};

  /// What the server says is waiting. Details arrive only while unlocked.
  List<Json> notices = const [];
  List<Json> requests = const [];

  /// Null while the server answers.
  ApiError? problem;

  /// When the server last answered.
  DateTime? seen;

  Timer? _poll, _reconnect, _silence;
  WebSocket? _events;
  String? _stream;
  int? _counter;
  var _failures = 0, _run = 0;
  var _running = false, _disposed = false, _refreshing = false;
  var _polling = false, _checkingUpdates = false;
  final _clock = Stopwatch()..start();
  Duration? _lastUpdateCheck, _lastWork;
  Duration? _pollInterval;
  var _hidden = false;
  Timer? _updatePoll;
  var _updateChanged = false;
  int? _connectingRun;
  final _over = <String>{};
  Map<String, bool>? _healthy;

  Readings? get readings => machine == null ? null : Readings(machine!);
  List<Json> get waitingChats => [for (final row in codex) if (row['state'] == 'waiting') row];
  Json get firstWaiting => notices.firstOrNull ?? waitingAgents.firstOrNull ?? waitingChats.first;
  int get waitingCount => waitingChats.length + (notices.length > waitingAgents.length ? notices.length : waitingAgents.length);
  List<Json> get waitingAgents => [for (final a in agents) if (waiting(a['state'])) a];

  void start({bool polling = true}) {
    if (_disposed || problem?.code == 'device_removed') return;
    setPolling(polling);
    if (_running) return;
    _running = true;
    _run++;
    _listen(_run);
  }

  void setPolling(bool on) {
    if (_polling == on) return;
    _polling = on;
    _schedulePoll();
    if (on) {
      if (_updateChanged) unawaited(loadUpdates());
      unawaited(refresh());
    }
    _scheduleUpdatePoll();
  }

  void setHidden(bool hidden) {
    if (_hidden == hidden) return;
    _hidden = hidden;
    _schedulePoll();
    if (!hidden && _polling) unawaited(refresh());
  }

  void _schedulePoll() {
    final interval = _polling
        ? Duration(seconds: _hidden && core?.has('alerts') == true ? 60 : 15)
        : null;
    if (interval == _pollInterval) return;
    _pollInterval = interval;
    _poll?.cancel();
    _poll = interval == null ? null : Timer.periodic(interval, (_) => refresh());
  }

  void stop() {
    _running = false;
    _run++;
    setPolling(false);
    _reconnect?.cancel();
    _heard();
    unawaited(_events?.close());
    _events = null;
  }

  Future<void> refresh() async {
    if (_refreshing || problem?.code == 'device_removed') return;
    _refreshing = true;
    try {
      final results = await Future.wait([api.get('/machine', ask: false), api.get('/services', ask: false)]);
      if (_disposed || problem?.code == 'device_removed') return;
      final recovered = problem != null;
      problem = null;
      onConnected?.call(recovered || seen == null);
      seen = DateTime.now();
      machine = results[0];
      final info = machine?['core'] as Json?;
      core = info == null ? null : CoreInfo(info);
      _schedulePoll();
      _setServices(results[1]);
      if (!hasCoreAlerts) _checkLimits();
      final last = _lastUpdateCheck;
      if (core?.has('updates') == true &&
          (_polling && _updateChanged || recovered || last == null ||
              _clock.elapsed - last >= const Duration(minutes: 30))) {
        unawaited(loadUpdates());
      }
      if (recovered && _events == null && _running) _listen(_run);
      // An unlock ends after ten idle minutes. Where nobody is asked, a request in time keeps it open.
      final work = _lastWork;
      if (!api.device.asks && (work == null || _clock.elapsed - work >= const Duration(minutes: 5))) {
        _lastWork = _clock.elapsed;
        unawaited(loadWork().catchError((_) {}));
      }
    } on ApiError catch (error) {
      if (_disposed || problem?.code == 'device_removed') return;
      if (error.code == 'sign_in_failed') onSignInFailed?.call();
      if (problem == null && (machine != null || _stream != null) && error.code == 'offline' &&
          updates?['core']?['state'] != 'updating') {
        _alert(AlertKind.offline, tr('Disconnected'), api.machine.name);
      }
      problem = error.code == 'sign_in_failed' && api.machine.awaiting ? const ApiError('group_waiting') : error;
    } finally {
      _refreshing = false;
    }
    if (!_disposed) notifyListeners();
  }

  void deviceRemoved() {
    stop();
    api.removed();
    problem = const ApiError('device_removed');
    notifyListeners();
  }

  void deviceRestored() {
    problem = null;
    notifyListeners();
  }

  void _scheduleUpdatePoll() {
    if (_polling && const ['core', 'windows_app'].any((part) => const ['updating', 'queued'].contains(updates?[part]?['state']))) {
      _updatePoll ??= Timer.periodic(const Duration(seconds: 15), (_) => loadUpdates());
    } else {
      _updatePoll?.cancel();
      _updatePoll = null;
    }
  }

  void _updateHint() {
    _updateChanged = true;
    if (_polling) unawaited(loadUpdates());
  }

  /// With [look], the core asks its public source right now. Older cores and cores asked a moment ago just answer.
  Future<void> loadUpdates({bool look = false}) async {
    if (core?.has('updates') != true || _disposed || _checkingUpdates) return;
    if (_polling) _updateChanged = false;
    _checkingUpdates = true;
    _lastUpdateCheck = _clock.elapsed;
    try {
      if (look) {
        try {
          await api.call('POST', '/updates/check', ask: false);
        } on ApiError {
          // The list below still tells what the core knows.
        }
      }
      final value = await api.get('/updates', query: {'platform': appPlatform}, ask: false);
      if (_disposed) return;
      updates = value;
      _scheduleUpdatePoll();
      notifyListeners();
    } on ApiError {
      // Keep the update status visible while the core restarts.
    } finally {
      _checkingUpdates = false;
      if (_polling && _updateChanged) unawaited(loadUpdates());
    }
  }

  /// With [app], the core goes on with the Windows app of its machine once it runs again.
  Future<void> updateCore(String version, {bool app = false}) =>
      _startUpdate('/updates/core', 'core', {'version': version, if (app) 'app': true});

  Future<void> updateApp(String version) => _startUpdate('/updates/app', 'windows_app', {'version': version});

  Future<void> _startUpdate(String path, String part, Json body) async {
    await api.call('POST', path, body: body);
    if (_disposed || updates == null) return;
    updates = {...updates!, part: {...updates![part] as Json, 'state': 'updating', 'error': null}};
    _scheduleUpdatePoll();
    notifyListeners();
    await loadUpdates();
  }

  Future<void> refreshServices() async {
    final data = await api.get('/services', ask: false);
    if (_disposed) return;
    _setServices(data);
    notifyListeners();
  }

  void _setServices(Json data) {
    services = (data['services'] as List).cast<Json>();
    serviceErrors = (data['errors'] as List).cast<Json>();
    final before = _healthy;
    _healthy = {for (final s in services) s['id'] as String: s['ok'] as bool};
    if (before == null || hasCoreAlerts) return;
    for (final service in services) {
      if (before[service['id']] == true && service['ok'] == false) {
        _alert(AlertKind.error, tr('{name} stopped or failed', {'name': service['name']}), api.machine.name);
      }
    }
  }

  /// Warns once when a reading passes its limit, and again only after it has come well down.
  void _checkLimits() {
    final now = readings!;
    for (final (name, value, limit) in [
      ('cpu', now.cpu, 90),
      ('ram', now.ram, 90),
      ('disk', now.diskPercent, 90),
      ('temperature', now.temperature, 85),
    ]) {
      if (value == null) continue;
      if (value >= limit && _over.add(name)) {
        final values = {'value': value.round()};
        final title = switch (name) {
          'cpu' => tr('CPU reached {value}%', values),
          'ram' => tr('RAM reached {value}%', values),
          'disk' => tr('Disk usage reached {value}%', values),
          _ => tr('Temperature reached {value}°C', values),
        };
        onAlert(Alert(AlertKind.limit, title, api.machine.name, DateTime.now(), machine: api.machine.id, resource: name));
      } else if (value < limit - 5) {
        _over.remove(name);
      }
    }
  }

  void _alert(AlertKind kind, String title, String detail) => onAlert(Alert(kind, title, detail, DateTime.now(), machine: api.machine.id));

  Future<void> _listen(int run) async {
    _reconnect?.cancel();
    if (!_running || run != _run || _events != null || _connectingRun == run) return;
    _connectingRun = run;
    try {
      final socket = await api.socket('/events',
          query: {'stream': ?_stream, if (_counter != null) 'after': '$_counter'}, ask: false);
      if (!_running || run != _run || _events != null) {
        unawaited(socket.close());
        return;
      }
      _events = socket;
      onConnected?.call(true);
      socket.pingInterval = const Duration(seconds: 30);
      _failures = 0;
      _heard();
      socket.listen((data) => receive(jsonDecode(data as String) as Json), onError: (_) {}, onDone: () {
        if (_events != socket) return;
        _events = null;
        _again(run);
      });
    } on ApiError catch (error) {
      if (error.code == 'sign_in_failed' && !_disposed) onSignInFailed?.call();
      _again(run);
    } finally {
      if (_connectingRun == run) _connectingRun = null;
    }
  }

  void _heard() {
    _silence?.cancel();
    _silence = null;
  }

  void networkAvailable() {
    if (!_running) return;
    _run++;
    unawaited(_events?.close());
    _events = null;
    _failures = 0;
    unawaited(_listen(_run));
  }

  void _again(int run) {
    if (!_running || run != _run) return;
    final seconds = [1, 2, 5, 15, 30, 60, 120, 300][_failures.clamp(0, 7)];
    _failures++;
    // Nothing polls in the background, so a server that stays silent is noticed here.
    _silence ??= Timer(const Duration(minutes: 2), () {
      if (_running && !_polling) unawaited(refresh());
    });
    _reconnect = Timer(Duration(seconds: seconds), () => _listen(run));
  }

  @visibleForTesting
  void receive(Json event) {
    if (_disposed) return;
    _counter = event['counter'] as int?;
    final data = event['data'];
    switch (event['type']) {
      case 'hello':
        _stream = event['stream'] as String;
        _updateHint();
        if (!_polling && problem != null) unawaited(refresh());
        if (hasCoreAlerts) unawaited(_catchUpAlerts());
      case 'reset':
        _stream = event['stream'] as String;
        if (!_polling && problem != null) unawaited(refresh());
        final all = data as Json;
        // A reset holds only what this device may see now, so what is missing must disappear.
        _terminal(all['terminal']);
        _agents(all['agents']);
        _codex(all['codex']);
        caughtUp = false;
        recentAlerts = const [];
        _alerts(all['alerts']);
        if (hasCoreAlerts) unawaited(_catchUpAlerts());
        _notices(all['requests']);
        _updateHint();
      case 'updates':
        _updateHint();
      case 'services':
        if (_polling) unawaited(refreshServices().catchError((_) {}));
      case 'alerts':
        _alerts(data);
        if (data is Json && data.containsKey('latest')) {
          unawaited(_catchUpAlerts());
        } else {
          onNotifications?.call(this);
        }
      case 'terminal':
        _terminal(data);
      case 'agents':
        _agents(data);
      case 'codex':
        _codex(data);
      case 'requests':
        _notices(data);
    }
    notifyListeners();
  }

  void _alerts(Object? data) {
    _hasEvents = data is Json && data.containsKey('latest');
    latestEnded = data is Json ? data['latest'] as int? : null;
    coreAlerts = data is Json ? (data['active'] as List).cast<Json>() : null;
    muteUntil = data is Json ? data['mute_until'] as num? : null;
  }

  Future<void> _catchUpAlerts() async {
    if (_fetching) {
      _againAlerts = true;
      return;
    }
    _fetching = true;
    do {
      _againAlerts = false;
      try {
        final data = await api.get('/alerts', ask: false);
        if (_disposed || problem?.code == 'device_removed') {
          _fetching = false;
          return;
        }
        if (_againAlerts || coreAlerts == null) continue;
        _alerts(data);
        recentAlerts = (data['recent'] as List? ?? const []).cast<Json>();
        caughtUp = true;
      } on ApiError {
        // Keep the stream's active rows. Retry history on the next frame or reconnect.
        caughtUp = false;
      }
    } while (_againAlerts && !_disposed && problem?.code != 'device_removed');
    _fetching = false;
    if (_disposed || problem?.code == 'device_removed') return;
    onNotifications?.call(this);
    notifyListeners();
  }

  Future<bool> testNotification() async {
    final result = Completer<bool>();
    int? id;
    void check() {
      if (id != null && !result.isCompleted && recentAlerts.any((row) => row['id'] == id && row['kind'] == 'test')) {
        result.complete(true);
      }
    }
    addListener(check);
    try {
      return await (() async {
        final reply = await api.call('POST', '/alerts/test', ask: false) as Json;
        id = reply['id'] as int;
        check();
        return result.future;
      })().timeout(const Duration(seconds: 10), onTimeout: () => false);
    } finally {
      removeListener(check);
    }
  }

  List<Json> _rows(Object? data) => data is Json ? (data['sessions'] as List).cast<Json>() : const [];

  void _terminal(Object? data) => sessions = _rows(data);

  void _agents(Object? data) {
    final before = {for (final a in agents) a['pane']: a['state']};
    agents = _rows(data);
    for (final agent in agents) {
      if (before[agent['pane']] == 'working' && agent['state'] == 'idle') {
        _alert(AlertKind.agent, tr('{name} finished', {'name': agentName(agent['agent'])}), api.machine.name);
      }
    }
  }

  void _codex(Object? data) {
    final previous = {for (final row in codex) row['id']: row};
    codex = (data as List? ?? const []).cast<Json>();
    for (final row in codex) {
      final id = row['id'] as String, state = row['state'];
      final old = previous[id];
      if (id == visibleThread || old?['state'] == state && old?['since'] == row['since']) continue;
      final waiting = state == 'waiting';
      final ended = state == 'idle' || state == 'failed';
      if (!waiting && !(ended && (old?['state'] == 'working' || old?['state'] == 'waiting'))) continue;
      onAlert(Alert(AlertKind.agent,
          waiting
              ? tr('{name} is waiting for you', {'name': 'Codex'})
              : state == 'failed'
              ? 'Codex: ${tr('Operation failed')}'
              : tr('{name} finished', {'name': 'Codex'}),
          api.machine.name, DateTime.now(), machine: api.machine.id,
          id: 'codex:$id:$state:${row['since']}', place: 'ai:$id'));
    }
  }

  void _notices(Object? data) {
    final known = {for (final n in notices) n['id']};
    notices = (data as List? ?? const []).cast<Json>();
    noticesKnown = true;
    for (final notice in notices) {
      if (!known.contains(notice['id'])) {
        final payload = requestNotification(notice, api.machine, deny: false);
        onAlert(Alert(AlertKind.agent, payload['title'] as String, payload['text'] as String, DateTime.now(),
            machine: api.machine.id, id: payload['id'] as String));
      }
    }
    final ids = {for (final n in notices) n['id']};
    requests = [for (final r in requests) if (ids.contains(r['id'])) r];
    onNotifications?.call(this);
    if (_polling && notices.isNotEmpty && api.unlocked.value) unawaited(loadRequests(ask: false).catchError((_) {}));
  }

  Future<void> loadRequests({bool ask = true}) async {
    final data = await api.get('/agents/requests', ask: ask);
    if (_disposed) return;
    requests = (data['requests'] as List).cast<Json>();
    notifyListeners();
  }

  Future<void> answer(String id, String decision, [Map<String, Object>? answers]) async {
    try {
      await api.call('POST', '/agents/requests/${segment(id)}', body: {'decision': decision, 'answers': ?answers},
          ask: decision != 'deny');
    } finally {
      if (!_disposed) {
        requests = [for (final r in requests) if (r['id'] != id) r];
        notifyListeners();
      }
    }
  }

  void _accessChanged() {
    if (_disposed) return;
    if (api.unlocked.value) onUnlock?.call();
    if (!api.unlocked.value) requests = const [];
    notifyListeners();
    if (!api.unlocked.value || !_polling) return;
    unawaited(loadWork().catchError((_) {}));
    if (notices.isNotEmpty) unawaited(loadRequests(ask: false).catchError((_) {}));
  }

  /// Sessions and agents, for the moment before the event stream brings them.
  Future<void> loadWork() async {
    if (api.can('terminal')) {
      _terminal(await api.get('/terminal/sessions', ask: false));
      if (_disposed) return;
      notifyListeners();
    }
    if (api.can('agents') && (core?.has('agents') ?? true)) {
      final data = await api.get('/agents/sessions', ask: false);
      if (_disposed) return;
      _agents(data);
      notifyListeners();
    }
  }

  @override
  void dispose() {
    stop();
    _disposed = true;
    api.unlocked.removeListener(_accessChanged);
    api.close();
    super.dispose();
  }
}
