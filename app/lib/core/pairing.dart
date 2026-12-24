import 'dart:convert';
import 'dart:math';

import 'package:crypto/crypto.dart';

import 'api.dart';
import 'device.dart';
import 'i18n.dart';

/// What `pitocore pair` prints: pitocore://pair?url=…&machine_id=…&secret=…
class PairLink {
  PairLink(this.url, this.machineId, this.secret);

  factory PairLink.parse(String text) {
    final uri = Uri.tryParse(text.trim());
    final query = uri?.queryParameters ?? const {};
    final origin = Uri.tryParse(query['url'] ?? '');
    final machine = query['machine_id'] ?? '', secret = query['secret'] ?? '';
    if (uri == null ||
        uri.scheme != 'pitocore' ||
        uri.host != 'pair' ||
        origin == null ||
        !safeOrigin(origin) ||
        !RegExp(r'^[0-9a-f]{32}$').hasMatch(machine) ||
        !RegExp(r'^[A-Za-z0-9_-]{43}$').hasMatch(secret)) {
      throw const ApiError('bad_link');
    }
    return PairLink(origin.origin, machine, secret);
  }

  final String url;
  final String machineId;
  final String secret;
}

/// The same six digits the server computes. Showing our own keeps a changed key from going unnoticed.
String checkCode(String secret, String publicKey, String unlockKey) {
  final bytes = sha256.convert(utf8.encode('$secret\n$publicKey\n$unlockKey')).bytes.take(8);
  final number = bytes.fold(BigInt.zero, (sum, byte) => (sum << 8) | BigInt.from(byte));
  return '${number % BigInt.from(1000000)}'.padLeft(6, '0');
}

class Pairing {
  Pairing(this.link, this.device, {this.identity, this.share = true});

  final PairLink link;
  final Device device;
  final ({String alias, String publicKey, String unlockKey})? identity;
  final bool share;
  final _client = newClient();
  late final _keyId = identity?.alias ??
      List.generate(16, (_) => Random.secure().nextInt(256).toRadixString(16).padLeft(2, '0')).join();
  var _done = false;
  var _closed = false;

  Uri _uri(String path) => Uri.parse('${link.url}/api/v1$path');

  /// Creates the keys, claims the pairing and returns the digits to compare.
  Future<String> claim() => reach(() async {
        final hello = await sendJson(_client, 'GET', _uri('/hello')) as Json;
        if (hello['api'] != 1 || hello['machine_id'] != link.machineId) throw const ApiError('wrong_machine');
        final public = identity?.publicKey ?? await device.createKey('$_keyId.session', guarded: false);
        final unlock = identity?.unlockKey ?? await device.createKey('$_keyId.unlock', guarded: true);
        final message = 'pitocore/v1/pair/${link.machineId}/${sha256.convert(utf8.encode(link.secret))}';
        await sendJson(_client, 'POST', _uri('/pair'), body: {
          'secret': link.secret,
          'name': (await device.info()).name,
          'public_key': public,
          'unlock_key': unlock,
          'signature': await device.sign('$_keyId.session', message),
          'unlock_signature':
              await device.sign('$_keyId.unlock', message, reason: device.asks ? tr('Pair with the server') : null),
        });
        return checkCode(link.secret, public, unlock);
      });

  /// Waits for the person at the server. Null means they refused, or the page was closed.
  Future<Machine?> approved() async {
    while (!_closed) {
      try {
        final data =
            await reach(() => sendJson(_client, 'POST', _uri('/pair/status'), body: {'secret': link.secret})) as Json;
        if (data['status'] == 'approved') {
          _done = true;
          return Machine(
              id: link.machineId,
              url: link.url,
              deviceId: data['device_id'] as String,
              keyId: _keyId,
              name: Uri.parse(link.url).host.split('.').first, share: share);
        }
        if (data['status'] == 'rejected') return null;
      } on ApiError catch (error) {
        if (error.code != 'offline' && error.code != 'busy') rethrow;
      }
      await Future<void>.delayed(const Duration(milliseconds: 1500));
    }
    return null;
  }

  Future<void> close() async {
    _closed = true;
    _client.close(force: true);
    if (_done || identity != null) return;
    for (final part in ['session', 'unlock']) {
      try {
        await device.deleteKey('$_keyId.$part');
      } on Exception {
        // The key was never made.
      }
    }
  }
}
