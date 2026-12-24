import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';

import 'api.dart';

enum LinkState { connecting, open, locked, lost, ended, replaced }

/// One attached tmux client, without any drawing. It reconnects by itself; tmux redraws the screen.
class TerminalLink {
  TerminalLink(this.api, this.session, {this.ask = true});

  final Api api;

  /// Whether the first connection may ask for the fingerprint by itself.
  final bool ask;

  /// The tmux id, such as `$3`.
  final String session;
  final state = ValueNotifier(LinkState.connecting);

  /// Receives decoded text. The terminal widget sets it.
  void Function(String text)? onText;

  WebSocket? _socket;
  Timer? _retry;
  var _cols = 80, _rows = 24, _failures = 0, _generation = 0;
  var _started = false, _closed = false;

  /// The widget calls this once it knows its size, and again whenever the size changes.
  void resize(int cols, int rows) {
    if (cols < 2 || rows < 2 || _started && cols == _cols && rows == _rows) return;
    _cols = cols;
    _rows = rows;
    if (_started) {
      _socket?.add(jsonEncode({'cols': cols, 'rows': rows}));
    } else {
      _started = true;
      _connect(ask: ask);
    }
  }

  void send(String text) {
    if (state.value == LinkState.open) _socket?.add(utf8.encode(text));
  }

  Future<void> unlock() async {
    await api.unlock();
    // The server says {"locked": false} on a live socket. A closed one needs a new connection.
    if (_socket == null && !_closed && state.value != LinkState.replaced) _connect(ask: false);
  }

  void retryNow() {
    if (_socket == null && !_closed) _connect(ask: true);
  }

  Future<void> _connect({required bool ask}) async {
    _retry?.cancel();
    final generation = ++_generation;
    if (_closed) return;
    state.value = LinkState.connecting;
    final (cols, rows) = (_cols, _rows);
    try {
      final socket = await api.socket('/terminal/sessions/${segment(session)}/attach',
          query: {'cols': '$cols', 'rows': '$rows'}, ask: ask);
      if (_closed || generation != _generation) {
        unawaited(socket.close());
        return;
      }
      _socket = socket;
      _failures = 0;
      if (cols != _cols || rows != _rows) socket.add(jsonEncode({'cols': _cols, 'rows': _rows}));
      // A chunked decoder keeps a Vietnamese letter that was split across two frames in one piece.
      final decoder = const Utf8Decoder(allowMalformed: true).startChunkedConversion(_TextSink((t) => onText?.call(t)));
      socket.pingInterval = const Duration(seconds: 20);
      socket.listen((data) {
        if (data is List<int>) {
          // Until tmux draws, the terminal would look empty rather than busy.
          if (state.value == LinkState.connecting) state.value = LinkState.open;
          decoder.add(data);
        } else if (data is String) {
          final notice = jsonDecode(data);
          if (notice case {'locked': final bool locked}) {
            locked ? _locked() : state.value = LinkState.open;
          }
        }
      }, onError: (_) {}, onDone: () => _dropped(socket));
    } on ApiError catch (error) {
      if (_closed || generation != _generation) return;
      switch (error.code) {
        case 'offline' || 'busy':
          _later();
        case 'not_found':
          state.value = LinkState.ended;
        default:
          state.value = LinkState.locked;
      }
    }
  }

  void _dropped(WebSocket socket) {
    if (_closed || socket != _socket) return;
    _socket = null;
    switch (socket.closeCode) {
      case 4004:
        state.value = LinkState.ended;
      case 4005:
        _retry?.cancel();
        state.value = LinkState.replaced;
      case 4003:
        _locked();
      default:
        _later();
    }
  }

  void _locked() {
    api.unlocked.value = false;
    state.value = LinkState.locked;
    if (!api.device.asks) unawaited(unlock().catchError((_) {}));
  }

  void _later() {
    state.value = LinkState.lost;
    final seconds = [1, 2, 4, 8, 15][_failures.clamp(0, 4)];
    _failures++;
    _retry = Timer(Duration(seconds: seconds), () => _connect(ask: false));
  }

  void close() {
    _closed = true;
    _retry?.cancel();
    onText = null;
    unawaited(_socket?.close());
    state.dispose();
  }
}

class _TextSink implements Sink<String> {
  _TextSink(this._write);

  final void Function(String) _write;

  @override
  void add(String data) => _write(data);

  @override
  void close() {}
}
