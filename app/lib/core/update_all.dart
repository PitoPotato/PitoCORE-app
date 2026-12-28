import 'dart:async';

import 'api.dart';
import 'app_state.dart';
import 'live.dart';
import 'this_pc.dart';

/// Why nothing can be updated on a machine from here.
enum Hold { offline, old, permission, manual, updating }

/// What this device can update on one machine: its core, and the PitoCORE app when it is a Windows PC.
class Offer {
  Offer._(this.live, {this.core, this.app, this.hold});

  factory Offer(Live live) {
    if (live.machine == null || live.problem != null) return Offer._(live, hold: Hold.offline);
    if (live.core == null) return Offer._(live, hold: Hold.old);
    final info = live.updates?['core'] as Json?, windows = live.updates?['windows_app'] as Json?;
    if (_busy(info) || _busy(windows)) return Offer._(live, hold: Hold.updating);
    final core = info?['available'] as String?;
    // The app on this very PC is updated by itself, as the last one.
    final app = isThisPc(live.api.machine) ? null : windows?['available'] as String?;
    if (core == null && app == null) return Offer._(live);
    if (!live.api.can('control') || !live.api.can('terminal')) return Offer._(live, hold: Hold.permission);
    final offer = Offer._(live,
        core: info?['can_update'] == true ? core : null, app: windows?['can_update'] == true ? app : null);
    return offer.ready ? offer : Offer._(live, hold: Hold.manual);
  }

  final Live live;

  /// The versions on offer.
  final String? core, app;
  final Hold? hold;

  bool get ready => core != null || app != null;
}

bool _busy(Json? part) => part?['state'] == 'updating' || part?['state'] == 'queued';

enum Phase { waiting, core, app, done, failed }

class Run {
  Phase step = Phase.waiting;

  /// Null after a failed core update, whose reason the core itself keeps.
  ApiError? error;

  bool get busy => step != Phase.done && step != Phase.failed;
}

/// Updates several machines at once, and this app after all of them. One machine never stops another.
/// Only the machines know what really happened, so nothing of this is saved: after a restart the app asks them again.
class UpdateAll {
  UpdateAll(this._state, {this.every = const Duration(seconds: 3)});

  final AppState _state;
  final Duration every;

  /// By the id of the machine, from the last start on.
  final runs = <String, Run>{};
  bool running = false;

  Future<void> start(List<Live> chosen, {bool self = false}) async {
    if (running) return;
    running = true;
    runs
      ..clear()
      ..addAll({for (final live in chosen) live.api.machine.id: Run()});
    _state.refreshed();
    try {
      await _unlock(chosen);
      await Future.wait([for (final live in chosen) _update(live, _run(live))]);
      // Last, because it closes this app.
      if (self) await _state.updates.install();
    } finally {
      running = false;
      _state.refreshed();
    }
  }

  Run _run(Live live) => runs[live.api.machine.id]!;

  void _set(Run run, Phase step, [ApiError? error]) {
    run
      ..step = step
      ..error = error;
    _state.refreshed();
  }

  /// One after another, since the phone shows one prompt at a time. Backing out stops everything before it began.
  Future<void> _unlock(List<Live> chosen) async {
    var asked = false;
    for (final live in chosen) {
      final api = live.api;
      if (!api.device.asks || api.unlocked.value) continue;
      try {
        if (asked) {
          try {
            await api.reuseUnlock();
            continue;
          } on ApiError {
            // The first prompt no longer counts.
          }
        }
        await api.unlock();
        asked = true;
      } on ApiError catch (error) {
        if (error.code == 'cancelled') {
          runs.clear();
          rethrow;
        }
        _set(_run(live), Phase.failed, error);
      }
    }
  }

  Future<void> _update(Live live, Run run) async {
    if (!run.busy) return;
    try {
      final offer = Offer(live);
      if (offer.core case final version?) {
        _set(run, Phase.core);
        // A core that can also update the app goes on with it after its restart, even without this device.
        await live.updateCore(version, app: !isThisPc(live.api.machine) && live.core!.has('app_update'));
        if (!await _settled(live, 'core')) return _set(run, Phase.failed);
        await live.refresh();
        // The new core has not asked its source yet.
        await live.loadUpdates(look: true);
      }
      if (isThisPc(live.api.machine)) return _set(run, Phase.done);
      final app = live.updates?['windows_app'] as Json?;
      if (!_busy(app)) {
        if (app?['available'] case final String version when app?['can_update'] == true) {
          _set(run, Phase.app);
          await live.updateApp(version);
        } else {
          return _set(run, Phase.done);
        }
      }
      _set(run, Phase.app);
      if (await _settled(live, 'windows_app')) return _set(run, Phase.done);
      _set(run, Phase.failed, appFailure(live.updates));
    } on ApiError catch (error) {
      _set(run, Phase.failed, error);
    } on Exception {
      _set(run, Phase.failed, const ApiError('offline'));
    }
  }

  /// Waits until [part] is done. The core is away for a while in the middle, which is expected.
  Future<bool> _settled(Live live, String part) async {
    final waited = Stopwatch()..start();
    while (_busy(live.updates?[part] as Json?)) {
      if (waited.elapsed > const Duration(minutes: 15)) throw const ApiError('update_timeout');
      await Future<void>.delayed(every);
      await live.loadUpdates();
    }
    return (live.updates?[part] as Json?)?['state'] == 'done';
  }
}

/// Why the last update of the Windows app failed, or null.
ApiError? appFailure(Json? updates) => switch (updates?['windows_app']) {
      {'state': 'failed' || 'rolled_back', 'error': final String code} => ApiError(code),
      {'state': 'failed' || 'rolled_back'} => const ApiError('interrupted'),
      _ => null,
    };
