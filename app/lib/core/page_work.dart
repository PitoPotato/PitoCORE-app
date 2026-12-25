import 'dart:async';

import 'package:flutter/foundation.dart';

/// Work that follows the window or activity, independently of live connections.
class PageWork {
  PageWork(this.visibility, {this.resume, this.pause, this.every, this.tick});

  void start() {
    visibility?.addListener(_changed);
    if (visible) _show();
  }

  final ValueListenable<bool>? visibility;
  final VoidCallback? resume, pause, tick;
  final Duration? every;
  Timer? _timer, _delay;
  bool _disposed = false;

  bool get visible => !_disposed && (visibility?.value ?? true);

  void _show() {
    if (every case final interval?) {
      _timer = Timer.periodic(interval, (_) => (tick ?? resume)?.call());
    }
    resume?.call();
  }

  void after(Duration delay, VoidCallback work, {bool replace = true}) {
    if (!visible || !replace && _delay != null) return;
    _delay?.cancel();
    _delay = Timer(delay, () {
      _delay = null;
      work();
    });
  }

  void cancelDelay() {
    _delay?.cancel();
    _delay = null;
  }

  void _changed() {
    if (visible) {
      _show();
    } else {
      _timer?.cancel();
      cancelDelay();
      pause?.call();
    }
  }

  void dispose() {
    _disposed = true;
    visibility?.removeListener(_changed);
    _timer?.cancel();
    cancelDelay();
  }
}
