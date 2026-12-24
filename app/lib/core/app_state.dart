import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/widgets.dart';

import 'api.dart';
import 'app_updates.dart';
import 'device.dart';
import 'journal.dart';
import 'live.dart';
import 'tunnel.dart';

/// The choices of the settings page.
class Prefs {
  /// Multiplies the text size of the system.
  double text = 1;
  double terminal = 14;

  /// One colour for the whole app, or null for a colour in each area.
  String? hue;

  /// 0 is still, 1 only fades, 2 is everything.
  int motion = 2;

  /// Whether the side bar shows icons only.
  bool compact = false;

  /// Opens the app at the machine used last instead of the main page.
  bool startAtMachine = false;

  /// The first steps on the main page, until the person closes them.
  bool tips = true;

  /// Closing the window leaves the app running next to the clock. Windows only.
  bool tray = false;

  /// Shows alerts as notifications of Windows while the app is not in front.
  bool notify = true;

  /// Where new versions of the app are looked for, or empty to ask only the paired machines.
  String updateSource = publicSource;

  /// The last version the person was told about.
  String? offered;

  Json toJson() => {
        'text': text,
        'terminal': terminal,
        'hue': hue,
        'motion': motion,
        'compact': compact,
        'start_at_machine': startAtMachine,
        'tips': tips,
        'tray': tray,
        'notify': notify,
        if (updateSource != publicSource) 'update_source': updateSource,
        'offered': offered,
      };

  void read(Json json) {
    text = ((json['text'] as num?)?.toDouble() ?? text).clamp(.8, 1.4);
    terminal = ((json['terminal'] as num?)?.toDouble() ?? terminal).clamp(9, 24);
    hue = json['hue'] as String?;
    motion = (json['motion'] as int? ?? motion).clamp(0, 2);
    compact = json['compact'] as bool? ?? compact;
    startAtMachine = json['start_at_machine'] as bool? ?? startAtMachine;
    tips = json['tips'] as bool? ?? tips;
    tray = json['tray'] as bool? ?? tray;
    notify = json['notify'] as bool? ?? notify;
    updateSource = json['update_source'] as String? ?? updateSource;
    offered = json['offered'] as String?;
  }
}

/// The paired machines and the choices kept on this device. No secret is written here: keys stay with the system.
class AppState extends ChangeNotifier {
  AppState(this.device, this._file, this.cache, {this.connect = Api.new});

  static Future<AppState> load(Device device) async {
    final info = await device.info();
    final state = AppState(device, File('${info.dir}${Platform.pathSeparator}app.json'), info.cache);
    await state._read();
    return state;
  }

  final Device device;
  final File _file;
  final String cache;

  String get folder => _file.parent.path;

  /// Tests put a pretend server here.
  final Api Function(Machine machine, Device device) connect;

  final machines = <Machine>[];
  final alerts = <Alert>[];
  final alertKinds = {...AlertKind.values};
  final commands = <String>[];
  final prefs = Prefs();
  final tunnels = <(String, int), Tunnel>{};
  final _live = <String, Live>{};
  final _delivered = <String, Set<String>>{};
  final _notifying = <String, Future<void>>{};
  String? _selected;
  Future<void> _writing = Future.value();
  var _active = true;
  bool background = false;
  Future<bool> Function()? mayInstall;
  void Function(String machine, String request)? reviewRequest;
  (String, String)? pendingReview;
  bool pendingAlerts = false;
  void Function()? openAlerts;
  late final updates = AppUpdates(this);

  Machine? get selected => machines.where((m) => m.id == _selected).firstOrNull ?? machines.firstOrNull;
  Live? get live => selected == null ? null : liveOf(selected!);
  /// The machines asked so far.
  Iterable<Live> get known => _live.values;
  Machine? machineOf(String? id) => machines.where((m) => m.id == id).firstOrNull;
  int get unseen => alerts.where((a) => !a.seen).length;

  Live liveOf(Machine machine) => _live.putIfAbsent(machine.id, () {
        final live = Live(connect(machine, device), onAlert: addAlert, onNotifications: _syncNotifications);
        live.addListener(() {
          if (machine.rememberNetwork(live.machine?['network'])) {
            _changed();
          } else {
            notifyListeners();
          }
          updates.announce();
        });
        if (_active || background) live.start(polling: _active);
        return live;
      });

  void select(Machine machine) {
    _selected = machine.id;
    _changed();
  }

  /// Pairing the same server again replaces its old entry and forgets the old keys.
  Future<void> add(Machine machine) async {
    final old = machines.where((m) => m.id == machine.id).firstOrNull;
    if (old != null) {
      machine
        ..name = old.name
        ..color = old.color
        ..network = old.network
        ..wakeRelay = old.wakeRelay;
      await remove(old);
    }
    machines.add(machine);
    _selected = machine.id;
    _changed();
  }

  Future<void> remove(Machine machine) async {
    machines.remove(machine);
    for (final key in [...tunnels.keys.where((k) => k.$1 == machine.id)]) {
      await closeTunnel(key);
    }
    _live.remove(machine.id)?.dispose();
    _sendNotifications(machine.id, const []);
    _delivered.remove(machine.id);
    for (final key in [machine.sessionKey, machine.unlockKey]) {
      try {
        await device.deleteKey(key);
      } on Exception {
        // It is already gone.
      }
    }
    _changed();
  }

  void recolor(Machine machine, String color) {
    machine.color = color;
    _changed();
  }

  void rename(Machine machine, String name) {
    machine.name = name;
    _changed();
  }

  void rememberWakeRelay(Machine machine, Machine relay) {
    if (machine.wakeRelay == relay.id) return;
    machine.wakeRelay = relay.id;
    _changed();
  }

  Future<Tunnel> openTunnel(Live live, int port) async {
    final key = (live.api.machine.id, port);
    final tunnel = tunnels[key] ?? await Tunnel.open(live.api, port);
    tunnels[key] = tunnel;
    notifyListeners();
    return tunnel;
  }

  Future<void> closeTunnel((String, int) key) async {
    await tunnels.remove(key)?.close();
    notifyListeners();
  }

  void addAlert(Alert alert) {
    final machine = alert.machine, id = alert.id;
    if (machine != null && id != null) {
      final ids = _delivered.putIfAbsent(machine, () => <String>{});
      if (!ids.add(id)) {
        final index = alerts.indexWhere((item) => item.machine == machine && item.id == id);
        if (index < 0 || !alertKinds.contains(alert.kind)) return;
        final before = alerts[index];
        if (before.title == alert.title && before.detail == alert.detail) return;
        alerts[index] = alert..seen = before.seen;
        _notify(alert);
        _changed();
        return;
      }
      if (ids.length > 2000) ids.remove(ids.first);
    }
    if (!alertKinds.contains(alert.kind)) return;
    alerts.insert(0, alert);
    if (alerts.length > 100) alerts.removeLast();
    _notify(alert);
    _changed();
  }

  void _notify(Alert alert) {
    // Android already shows what the core sends through syncNotifications.
    if (!prefs.notify || Platform.isAndroid && alert.id != null) return;
    unawaited(device.notify(alert.title, alert.detail).catchError((_) {}));
  }

  void _sendNotifications(String machine, List<Json> items) {
    final previous = _notifying[machine] ?? Future<void>.value();
    final next = previous.then((_) => device.syncNotifications(machine, items)).catchError((_) {});
    _notifying[machine] = next;
    unawaited(next.whenComplete(() {
      if (_notifying[machine] == next) _notifying.remove(machine);
    }));
  }

  void _syncNotifications(Live live) {
    final machine = live.api.machine;
    final active = [for (final row in live.coreAlerts ?? const <Json>[]) serverAlert(row, machine)];
    final recent = live.recentAlerts.map((row) => serverAlert(row, machine));
    for (final alert in [...active.reversed, ...recent.toList().reversed]) {
      addAlert(alert);
    }
    if (!live.noticesKnown && live.coreAlerts == null) return;
    _sendNotifications(machine.id, [
      for (final alert in active)
        if (alertKinds.contains(alert.kind)) {'id': alert.id, 'title': alert.title, 'text': alert.detail},
      if (alertKinds.contains(AlertKind.agent))
        for (final notice in live.notices) requestNotification(notice, machine, deny: live.core?.has('updates') ?? true),
    ]);
  }

  Future<void> initRuntime({required bool active}) async {
    _active = active;
    background = await device.backgroundEnabled();
    device.onRuntime = (event) async {
      switch (event['type']) {
        case 'network':
          for (final live in _live.values) {
            live.networkAvailable();
          }
        case 'background':
          _background(event['on'] == true);
        case 'deny':
          final machine = machineOf(event['machine'] as String?);
          final request = event['request'];
          if (machine != null && request is String) {
            final live = liveOf(machine);
            try {
              await live.answer(request, 'deny');
            } on ApiError catch (error) {
              if (error.code == 'listener_required') {
                await Future<void>.delayed(const Duration(seconds: 1));
                await live.answer(request, 'deny');
              }
            }
          }
        case 'review':
          if (event case {'machine': final String machine, 'request': final String request}) {
            final review = reviewRequest;
            if (review == null) {
              pendingReview = (machine, request);
            } else {
              review(machine, request);
            }
          }
        case 'alerts':
          final open = openAlerts;
          if (open == null) {
            pendingAlerts = true;
          } else {
            open();
          }
      }
    };
    if (background) _background(true);
  }

  Future<void> setBackground(bool on) async {
    await device.setBackground(on);
    _background(on);
  }

  void _background(bool on) {
    background = on;
    if (on) {
      for (final machine in machines) {
        liveOf(machine).start(polling: _active);
      }
    } else if (!_active) {
      for (final live in _live.values) {
        live.stop();
      }
    }
    notifyListeners();
  }

  /// One alert, or all of them.
  void markSeen([Alert? only]) {
    if (unseen == 0) return;
    for (final alert in only == null ? alerts : [only]) {
      alert.seen = true;
    }
    _changed();
  }

  void clearAlerts() {
    alerts.clear();
    _changed();
  }

  void setPrefs(void Function(Prefs prefs) change) {
    change(prefs);
    _changed();
  }

  void toggleAlert(AlertKind kind) {
    alertKinds.contains(kind) ? alertKinds.remove(kind) : alertKinds.add(kind);
    for (final live in _live.values) {
      _syncNotifications(live);
    }
    _changed();
  }

  void addCommand(String command) {
    commands
      ..remove(command)
      ..insert(0, command);
    _changed();
  }

  void removeCommand(String command) {
    commands.remove(command);
    _changed();
  }

  void setActive(bool active) {
    if (_active == active) return;
    _active = active;
    for (final live in _live.values) {
      if (active || background) {
        live.start(polling: active);
      } else {
        live.stop();
      }
    }
  }

  /// Completes once everything changed so far is on disk.
  Future<void> get saved => _writing;

  /// Something outside the saved choices changed.
  void refreshed() {
    notifyListeners();
    updates.announce();
  }

  void _changed() {
    notifyListeners();
    _writing = _writing.then((_) => _write()).catchError((Object error) => Journal.add('Saving failed: $error'));
  }

  Future<void> _write() async {
    final text = jsonEncode({
      'machines': machines,
      'selected': _selected,
      'alerts': alerts,
      'alert_kinds': [for (final kind in alertKinds) kind.name],
      'commands': commands,
      'prefs': prefs,
      'delivered': {for (final entry in _delivered.entries) entry.key: entry.value.toList()},
    });
    await _file.parent.create(recursive: true);
    final next = File('${_file.path}.new');
    await next.writeAsString(text, flush: true);
    await next.rename(_file.path);
  }

  Future<void> _read() async {
    if (!await _file.exists()) return;
    try {
      final data = jsonDecode(await _file.readAsString()) as Json;
      machines.addAll((data['machines'] as List).cast<Json>().map(Machine.fromJson));
      _selected = data['selected'] as String?;
      alerts.addAll((data['alerts'] as List).cast<Json>().map(Alert.fromJson));
      commands.addAll((data['commands'] as List).cast<String>());
      prefs.read(data['prefs'] as Json? ?? const {});
      for (final entry in (data['delivered'] as Json? ?? const {}).entries) {
        _delivered[entry.key] = (entry.value as List).cast<String>().toSet();
      }
      alertKinds
        ..clear()
        ..addAll((data['alert_kinds'] as List).cast<String>().map(AlertKind.values.byName));
    } on Object {
      // Keep a damaged file for a person to look at, and start empty.
      machines.clear();
      alerts.clear();
      await _file.rename('${_file.path}.damaged');
    }
  }

  @override
  void dispose() {
    updates.stop();
    for (final tunnel in tunnels.values) {
      unawaited(tunnel.close());
    }
    for (final live in _live.values) {
      live.dispose();
    }
    super.dispose();
  }
}

class Scope extends InheritedNotifier<AppState> {
  const Scope({super.key, required AppState state, required super.child}) : super(notifier: state);

  static AppState of(BuildContext context) => context.dependOnInheritedWidgetOfExactType<Scope>()!.notifier!;
  static AppState read(BuildContext context) => context.getInheritedWidgetOfExactType<Scope>()!.notifier!;
}
