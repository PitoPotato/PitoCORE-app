import 'dart:async';
import 'dart:io';

import 'api.dart';

/// Opens a port of the server on this device's own loopback, so a page and its sockets work unchanged.
class Tunnel {
  Tunnel._(this._server, this._api, this.remotePort) {
    _server.listen(_carry, onError: (_) {});
  }

  static Future<Tunnel> open(Api api, int port) async {
    ServerSocket server;
    try {
      server = await ServerSocket.bind(InternetAddress.loopbackIPv4, port);
    } on SocketException {
      server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    }
    return Tunnel._(server, api, port);
  }

  final ServerSocket _server;
  final Api _api;
  final int remotePort;
  final _open = <Socket>{};

  String get url => 'http://127.0.0.1:${_server.port}/';

  Future<void> _carry(Socket local) async {
    _open.add(local);
    WebSocket? remote;
    Future<Object?> up = Future.value();
    try {
      remote = await _api.socket('/ports/$remotePort/tunnel', ask: false);
      up = remote.addStream(local);
      final down = local.addStream(remote.where((data) => data is List<int>).cast<List<int>>());
      await Future.any([up, down]);
    } on Exception {
      // Either side may hang up at any time. The browser shows that by itself.
    } finally {
      _open.remove(local);
      local.destroy();
      // A socket cannot be closed while it still takes in a stream.
      unawaited(up.then((_) => remote?.close(), onError: (_) => remote?.close()).catchError((_) => null));
    }
  }

  Future<void> close() async {
    await _server.close();
    for (final socket in [..._open]) {
      socket.destroy();
    }
  }
}
