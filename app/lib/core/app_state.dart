import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:flutter/widgets.dart';

import 'api.dart';
import 'app_updates.dart';
import 'update_all.dart';
import 'device.dart';
import 'group.dart';
import 'journal.dart';
import 'live.dart';
import 'tunnel.dart';
import 'i18n.dart';
import 'widget_feed.dart';

/// The choices of the settings page.
class Prefs {
  /// Multiplies the text size of the system.
  double text = 1;
  double terminal = 14;

  String language = 'en';

  /// One colour for the whole app, or null for a colour in each area.
  String? hue;

  /// 0 is still, 1 only fades, 2 is everything.
  int motion = 2;

  /// How the app is drawn, and the layouts that differ from those of the style. The names are those of `ui/layouts.dart`.
  String style = 'water';
  Map<String, String> layouts = {};

  /// The small choices that differ from the style and the layouts. The names are those of `ui/details.dart`.
  Map<String, String> details = {};

  /// Whether the person went through the looks once. A new installation and an update from an older version start there.
  bool looked = true;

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
        'language': language,
        'hue': hue,
        'motion': motion,
        'style': style,
        'layouts': layouts,
        'details': details,
        'looked': looked,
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
    language = json['language'] as String? ?? 'vi';
    hue = json['hue'] as String?;
    motion = (json['motion'] as int? ?? motion).clamp(0, 2);
    style = json['style'] as String? ?? style;
    layouts = (json['layouts'] as Json?)?.cast<String, String>() ??
        // Before there were layouts, the side bar was either collapsed or not.
        {if (json['compact'] case final bool compact) 'side': compact ? 'icons' : 'names'};
    details = (json['details'] as Json?)?.cast<String, String>() ?? {};
    looked = json['looked'] == true;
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
  AppState(this.device, this._file, this.cache, {this.connect = Api.new, File? groupFile}) {
    group = DeviceGroup(this, groupFile);
  }

  static Future<AppState> load(Device device) async {
    final info = await device.info();
    final folder = Directory(info.dir);
    final state = AppState(device, File.fromUri(folder.uri.resolve('app.json')), info.cache,
        groupFile: File.fromUri(folder.uri.resolve('group.json')));
    await state._read();
    await loadLanguage(state.prefs.language);
    state.prefs.language = language;
    if (device is NativeDevice) await device.setLanguage();
    await state.group.load();
    return state;
  }

  final Device device;
  final File _file;
  final String cache;
  late final DeviceGroup group;
  bool _disposed = false;
  bool get disposed => _disposed;

  String get folder => _file.parent.path;

  /// Tests put a pretend server here.
  final Api Function(Machine machine, Device device) connect;

  final machines = <Machine>[];
  bool tourPending = false;
  bool _pairedBefore = false;

  void _firstPairing() {
    if (!_pairedBefore && machines.isEmpty) tourPending = true;
    _pairedBefore = true;
  }
  final alerts = <Alert>[];
  final alertKinds = {...AlertKind.values};
  final _books = <String, NotificationBook>{};
  NotificationBook noticesFor(String id) => _books.putIfAbsent(id, () => NotificationBook(alertKinds));
  bool notificationDecided = false;
  bool canNotify = true;
  (String, String)? pendingNotice;
  void Function(String machine, String place)? openNotice;
  WidgetSettings? pendingWidgetSettings;
  void Function(WidgetSettings)? openWidgetSettings;
  final commands = <String>[];
  final prefs = Prefs();
  final tunnels = <(String, int), Tunnel>{};
  final _live = <String, Live>{};
  final _delivered = <String, Set<String>>{};
  final _logServices = <String, List<String>>{};
  List<String> logServices(String id) => _logServices[id] ?? const [];
  void saveLogServices(String id, Set<String> services) {
    _logServices[id] = services.toList();
    _changed();
  }

  final _chatSettings = <String, Json>{};
  Json chatSettings(String machine) => _chatSettings[machine] ?? const {};

  void saveChatSettings(String machine, Json value) {
    _chatSettings[machine] = value;
    _changed();
  }
  final _notifying = <String, Future<void>>{};
  String? _selected;
  Future<void> _writing = Future.value();
  Future<void> _languageChange = Future.value();
  var _active = true;
  final pageVisible = ValueNotifier(true);
  bool background = false;
  Future<bool> Function()? mayInstall;
  void Function(String machine, String request)? reviewRequest;
  (String, String)? pendingReview;
  bool pendingAlerts = false;
  void Function()? openAlerts;
  late final updates = AppUpdates(this);
  late final updateAll = UpdateAll(this);

  Machine? get selected => machines.where((m) => m.id == _selected).firstOrNull ?? machines.firstOrNull;
  Live? get live => selected == null ? null : liveOf(selected!);
  /// The machines asked so far.
  Iterable<Live> get known => _live.values;
  Machine? machineOf(String? id) => machines.where((m) => m.id == id).firstOrNull;
  int get unseen => alerts.where((a) => !a.seen).length;

  Live liveOf(Machine machine) => _live.putIfAbsent(machine.id, () {
        final api = connect(machine, device);
        final live = Live(api, onAlert: addAlert, onNotifications: _syncNotifications,
            onConnected: (fresh) => group.connected(api, fresh: fresh), onUnlock: () => group.connected(api, unlocked: true),
            onSignInFailed: () => group.lost(api));
        final removed = group.removed(machine);
        if (removed) live.deviceRemoved();
        live.addListener(() {
          if (machine.rememberNetwork(live.machine?['network'])) {
            _changed();
          } else {
            notifyListeners();
          }
          updates.announce();
        });
        if (!removed && (_active || background)) {
          if (Platform.isWindows) live.setHidden(!pageVisible.value);
          live.start(polling: _active);
        }
        return live;
      });

  void select(Machine machine) {
    _selected = machine.id;
    _changed();
  }

  /// Pairing the same server again replaces its old entry and forgets the old keys.
  Future<void> add(Machine machine) async {
    _firstPairing();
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

  bool hasMachine(Machine machine) => !_disposed && machines.contains(machine);

  void attachGroupMachine(Machine machine) {
    _firstPairing();
    final old = machineOf(machine.id);
    if (old != null) {
      final index = machines.indexOf(old);
      machine
        ..name = old.name
        ..color = old.color
        ..network = old.network
        ..wakeRelay = old.wakeRelay;
      machines[index] = machine;
      _live.remove(old.id)?.dispose();
    } else {
      machines.add(machine);
    }
    _changed();
  }

  void markDeviceRemoved(Machine machine) {
    _live[machine.id]?.deviceRemoved();
    for (final key in tunnels.keys.where((k) => k.$1 == machine.id).toList()) {
      unawaited(closeTunnel(key));
    }
    _sendNotifications(machine.id, const []);
  }

  void resumeDevice(Machine machine) {
    if (!hasMachine(machine)) return;
    final live = liveOf(machine)..deviceRestored();
    if (_active || background) live.start(polling: _active);
  }

  void groupChanged() {
    if (!_disposed) notifyListeners();
  }

  Future<void> saveMachines() {
    if (!_disposed) notifyListeners();
    final writing = _writing.then((_) => _write());
    _writing = writing.catchError((Object _) => Journal.add('Saving machines failed'));
    return writing;
  }

  Future<void> remove(Machine machine) async {
    machines.remove(machine);
    group.machineListChanged();
    for (final key in [...tunnels.keys.where((k) => k.$1 == machine.id)]) {
      await closeTunnel(key);
    }
    _live.remove(machine.id)?.dispose();
    _sendNotifications(machine.id, const []);
    _delivered.remove(machine.id);
    _chatSettings.remove(machine.id);
    _logServices.remove(machine.id);
    _books.remove(machine.id);
    for (final key in [if (!group.keepKeys(machine.keyId)) ...[machine.sessionKey, machine.unlockKey]]) {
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
    group.machineListChanged();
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

  bool _remember(Alert alert) {
    final machine = alert.machine, id = alert.id;
    if (machine != null && id != null) {
      final ids = _delivered.putIfAbsent(machine, () => <String>{});
      if (!ids.add(id)) {
        final index = alerts.indexWhere((item) => item.machine == machine && item.id == id);
        if (index < 0) return false;
        final before = alerts[index];
        if (before.kind == alert.kind && before.detail == alert.detail && before.place == alert.place) return false;
        alerts[index] = alert..seen = before.seen;
        return true;
      }
      if (ids.length > 2000) ids.remove(ids.first);
    }
    if (alert.fixed != null) {
      alerts.removeWhere((a) => a.machine == machine && a.id == alert.fixed);
    }
    alerts.insert(0, alert);
    if (alerts.length > 500) alerts.removeLast();
    return true;
  }

  void addAlert(Alert alert) {
    if (!_remember(alert)) return;
    _changed();
    final id = alert.machine;
    final category = switch (alert.kind) {
      AlertKind.error => 'faults',
      AlertKind.limit => alert.resource ?? 'updates',
      _ => alert.kind.name,
    };
    if (id != null && !noticesFor(id).choices.contains(category)) return;
    if ((alert.id == null || alert.id!.startsWith('codex:')) && (Platform.isAndroid || prefs.notify)) {
      unawaited(device.notify(alert.title, alert.detail, machine: id,
          place: alert.place ?? (alert.kind == AlertKind.agent ? 'ai' : 'overview')).catchError((_) {}));
    }
  }

  void _sendNotifications(String machine, List<Json> items, {bool persist = false}) {
    final previous = _notifying[machine] ?? Future<void>.value();
    final saved = _writing;
    final next = previous.then((_) async {
      if (persist) await saved;
      await device.syncNotifications(machine, items);
    }).catchError((_) {});
    _notifying[machine] = next;
    unawaited(next.whenComplete(() {
      if (_notifying[machine] == next) _notifying.remove(machine);
    }));
  }

  void _syncNotifications(Live live) {
    final machine = live.api.machine;
    if (!hasMachine(machine) || !live.noticesKnown && live.coreAlerts == null) return;
    final book = noticesFor(machine.id), active = live.coreAlerts;
    final allowed = Platform.isAndroid ? canNotify : prefs.notify;
    final items = <Json>[];
    var changed = false;
    if (live.fetchingEvents) {
      // The first frame is the baseline. An event arriving during the first GET is already new.
      if (book.cursor == null) {
        book.cursor = live.latestEnded ?? 0;
        changed = true;
      }
      for (final entry in book.open.entries) {
        items.add({'id': entry.value['summary'] ?? entry.key, 'keep': true});
      }
    } else if (active != null) {
      for (final row in [...live.recentAlerts.reversed, ...active.reversed]) {
        changed = _remember(serverAlert(row, machine)) || changed;
      }
      final before = book.cursor, count = book.open.length;
      items.addAll(book.apply(machine, active, live.recentAlerts, muted: live.muteUntil != null,
          complete: live.caughtUp, now: DateTime.now().millisecondsSinceEpoch ~/ 1000, allowed: allowed));
      changed |= before != book.cursor || count != book.open.length || items.any((item) => item['keep'] != true);
    }
    if (changed) _changed();
    _sendNotifications(machine.id, [
      ...items,
      if (allowed && book.choices.contains('agent'))
        for (final notice in live.notices) requestNotification(notice, machine, deny: live.core?.has('updates') ?? true),
    ], persist: changed && items.isNotEmpty);
  }

  void chooseNotice(Machine machine, String kind, bool on) {
    final choices = noticesFor(machine.id).choices;
    on ? choices.add(kind) : choices.remove(kind);
    _changed();
    final live = _live[machine.id];
    if (live != null) _syncNotifications(live);
  }

  void permissionChanged(bool allowed) {
    if (canNotify == allowed) return;
    canNotify = allowed;
    for (final live in _live.values) {
      _syncNotifications(live);
    }
  }

  Future<void> initRuntime({required bool active}) async {
    final widgets = WidgetFeed(this);
    _active = active;
    pageVisible.value = active;
    background = await device.backgroundEnabled();
    if (Platform.isAndroid) {
      await widgets.start();
      final status = await device.notificationStatus();
      notificationDecided |= status['decided'] == true;
      canNotify = status['permission'] == true;
    }
    for (final machine in machines.where(group.refused)) {
      unawaited(group.retry(machine).catchError((Object _) {}));
    }
    device.onRuntime = (event) async {
      switch (event['type']) {
        case 'windowVisibility':
          setWindowVisible(event['visible'] == true);
        case 'widget':
          await widgets.refresh(event['on'] == true, active: _active, force: event['force'] == true);
        case 'widgetHistory':
          widgets.historyDemand(event['metrics']);
        case 'widgetSettings':
          final settings = WidgetSettings.fromJson(event);
          final open = openWidgetSettings;
          if (open == null) {
            pendingWidgetSettings = settings;
          } else {
            open(settings);
          }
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
          if (event case {'machine': final String machine, 'place': final String place}) {
            final open = openNotice;
            if (open == null) {
              pendingNotice = (machine, place);
            } else {
              open(machine, place);
            }
            break;
          }
          final open = openAlerts;
          if (open == null) {
            pendingAlerts = true;
          } else {
            open();
          }
      }
    };
    if (device case final NativeDevice native when Platform.isWindows) {
      setWindowVisible(await native.windowVisible());
    }
    if (_active || background) {
      for (final machine in machines) {
        liveOf(machine);
      }
    }
  }

  Future<void> setBackground(bool on) async {
    notificationDecided = true;
    _changed();
    await device.setBackground(on);
    if (on) permissionChanged(true);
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
    final notify = prefs.notify;
    change(prefs);
    if (prefs.notify != notify) {
      for (final live in _live.values) {
        _syncNotifications(live);
      }
    }
    _changed();
  }

  Future<void> setLanguage(String code) {
    final change = _languageChange.then((_) async {
      if (_disposed || code == prefs.language) return;
      await loadLanguage(code);
      prefs.language = language;
      final writing = _writing.then((_) => _write());
      _writing = writing.catchError((Object _) => Journal.add('Saving language failed'));
      if (!_disposed) notifyListeners();
      final native = device;
      await Future.wait([writing, if (native is NativeDevice) native.setLanguage()]);
    });
    _languageChange = change.catchError((Object _) {});
    return change;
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
    if (active) {
      for (final machine in machines) {
        liveOf(machine);
      }
    }
    for (final live in _live.values) {
      if (active || background) {
        live.start(polling: active);
      } else {
        live.stop();
      }
    }
  }

  void setWindowVisible(bool visible) {
    if (_disposed || pageVisible.value == visible) return;
    for (final live in _live.values) {
      live.setHidden(!visible);
    }
    pageVisible.value = visible;
  }

  /// Completes once everything changed so far is on disk.
  Future<void> get saved async {
    await group.saved;
    await _languageChange;
    await _writing;
  }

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
      'paired_before': _pairedBefore || machines.isNotEmpty,
      'selected': _selected,
      'alerts': alerts,
      'alert_kinds': [for (final kind in alertKinds) kind.name],
      'notification_decided': notificationDecided,
      'chat_settings': _chatSettings,
      'log_services': _logServices,
      'notifications': {for (final m in machines) m.id: noticesFor(m.id)},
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
    if (!await _file.exists()) {
      prefs.looked = false;
      return;
    }
    try {
      final data = jsonDecode(await _file.readAsString()) as Json;
      machines.addAll((data['machines'] as List? ?? const []).cast<Json>().map(Machine.fromJson));
      _pairedBefore = machines.isNotEmpty || data['paired_before'] == true;
      _selected = data['selected'] as String?;
      alerts.addAll((data['alerts'] as List? ?? const []).cast<Json>().map(Alert.fromJson));
      commands.addAll((data['commands'] as List? ?? const []).cast<String>());
      prefs.read(data['prefs'] as Json? ?? const {});
      for (final entry in (data['delivered'] as Json? ?? const {}).entries) {
        _delivered[entry.key] = (entry.value as List).cast<String>().toSet();
      }
      final kinds = data['alert_kinds'] as List?;
      if (kinds != null) {
        alertKinds
          ..clear()
          ..addAll(kinds.cast<String>().map(AlertKind.values.byName));
      }
      notificationDecided = data['notification_decided'] == true;
      _chatSettings.addAll((data['chat_settings'] as Json? ?? const {}).cast<String, Json>());
      for (final entry in (data['log_services'] as Json? ?? const {}).entries) {
        _logServices[entry.key] = (entry.value as List).cast<String>();
      }
      for (final machine in machines) {
        _books[machine.id] = NotificationBook(alertKinds, data['notifications']?[machine.id] as Json?);
      }
    } on Object {
      // Keep a damaged file for a person to look at, and start empty.
      machines.clear();
      alerts.clear();
      await _file.rename('${_file.path}.damaged');
    }
  }

  @override
  void dispose() {
    _disposed = true;
    group.dispose();
    updates.stop();
    for (final tunnel in tunnels.values) {
      unawaited(tunnel.close());
    }
    for (final live in _live.values) {
      live.dispose();
    }
    pageVisible.dispose();
    super.dispose();
  }
}

class Scope extends InheritedNotifier<AppState> {
  const Scope({super.key, required AppState state, required super.child}) : super(notifier: state);

  static AppState of(BuildContext context) => context.dependOnInheritedWidgetOfExactType<Scope>()!.notifier!;
  static AppState read(BuildContext context) => context.getInheritedWidgetOfExactType<Scope>()!.notifier!;
  static ValueListenable<bool>? pageVisibilityOf(BuildContext context) =>
      context.getInheritedWidgetOfExactType<Scope>()?.notifier?.pageVisible;
}
