import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';

import 'api.dart';
import 'device.dart';

const groupLimit = 16 * 1024;
const admitSeconds = 30 * 86400;
const statementPrefix = 'pitocore/v1/statement\n';
final _machineId = RegExp(r'^[0-9a-f]{32}$');
final _hex = RegExp(r'^[0-9a-f]{64}$');
final _origin = RegExp(r'^https://(\[[0-9a-f:.]+\]|[a-z0-9.-]+)(:\d{1,5})?$', caseSensitive: false);
final _secret = RegExp(r'^[A-Za-z0-9_-]{43}$');
final _name = RegExp(r'[\x00-\x1f\x7f-\x9f\u2028\u2029]');

int get unixNow => DateTime.now().millisecondsSinceEpoch ~/ 1000;
String digest(String value) => sha256.convert(utf8.encode(value)).toString();
String admittedId(String key) => digest(key).substring(0, 24);

String joinSecret() {
  final random = Random.secure();
  return base64Url.encode(List.generate(32, (_) => random.nextInt(256))).replaceAll('=', '');
}

bool groupName(Object? value) =>
    value is String &&
    value.trim().isNotEmpty &&
    value.runes.length <= 60 &&
    utf8.encode(value).length <= 240 &&
    !_name.hasMatch(value);

String deviceName(String name) {
  final clean = name.replaceAll(_name, ' ').trim();
  return clean.isEmpty ? 'PitoCORE device' : String.fromCharCodes(clean.runes.take(60));
}

String? groupOrigin(Object? value) {
  if (value is! String || !_origin.hasMatch(value)) return null;
  try {
    final uri = Uri.parse(value);
    return uri.host.isNotEmpty && uri.port > 0 && uri.port <= 65535 ? uri.origin : null;
  } on FormatException {
    return null;
  }
}

List<Json> groupRows(Object? value) => value is List ? value.whereType<Json>().toList() : [];

Json? _object(String value) {
  try {
    final data = jsonDecode(value);
    return data is Json ? data : null;
  } on FormatException {
    return null;
  }
}

Uint8List? _base64(Object? value) {
  if (value is! String || value.length > 256) return null;
  try {
    final bytes = base64.decode(value);
    return base64.encode(bytes) == value ? bytes : null;
  } on FormatException {
    return null;
  }
}

Uint8List? publicPoint(Object? value) {
  final der = _base64(value);
  if (der == null || der.length != 91) return null;
  final point = Uint8List.sublistView(der, 27);
  final canonical = publicKeyDer(point);
  for (var index = 0; index < 27; index++) {
    if (canonical[index] != der[index]) return null;
  }
  return point;
}

Uint8List? _rawSignature(Object? value) {
  final der = _base64(value);
  if (der == null || der.length < 8 || der.length > 72 || der[0] != 0x30 || der[1] != der.length - 2) return null;
  final raw = Uint8List(64);
  var offset = 2;
  for (var part = 0; part < 2; part++) {
    if (offset + 2 > der.length || der[offset++] != 2) return null;
    var length = der[offset++];
    if (length < 1 || length > 33 || offset + length > der.length || der[offset] >= 128) return null;
    if (length > 1 && der[offset] == 0) {
      if (der[offset + 1] < 128) return null;
      offset++;
      length--;
    }
    if (length > 32) return null;
    raw.setRange((part + 1) * 32 - length, (part + 1) * 32, der, offset);
    offset += length;
  }
  return offset == der.length ? raw : null;
}

class GroupPeer {
  const GroupPeer(this.name, this.publicKey, this.unlockKey);

  static GroupPeer? read(Object? value) {
    if (value case {'name': final String name, 'public_key': final String session, 'unlock_key': final String unlock}
        when groupName(name) && session != unlock && publicPoint(session) != null && publicPoint(unlock) != null) {
      return GroupPeer(name, session, unlock);
    }
    return null;
  }

  final String name, publicKey, unlockKey;
  List<String> get keys => [publicKey, unlockKey];
  Json toJson() => {'name': name, 'public_key': publicKey, 'unlock_key': unlockKey};
}

class GroupMachine {
  const GroupMachine(this.id, this.url, this.name, {this.waiting = false});

  static GroupMachine? read(Object? value) {
    if (value case {'machine_id': final String id, 'url': final String url, 'name': final String name}
        when _machineId.hasMatch(id) && groupName(name)) {
      final origin = groupOrigin(url);
      if (origin != null) return GroupMachine(id, origin, name, waiting: (value as Json)['waiting'] == true);
    }
    return null;
  }

  final String id, url, name;
  final bool waiting;
  Json toJson() => {'machine_id': id, 'url': url, 'name': name, if (waiting) 'waiting': true};
}

class GroupStatement {
  GroupStatement._(this.envelope, this.data);

  // Only used for envelopes already checked and stored by this app.
  factory GroupStatement.saved(Json envelope) =>
      GroupStatement._(envelope, jsonDecode(envelope['body'] as String) as Json);

  static Future<GroupStatement?> verify(Device device, Json envelope, Set<String> trusted) async {
    if (envelope case {'body': final String body, 'signer': final String signer, 'signature': final String proof}
        when envelope.length == 3 &&
            trusted.contains(signer) &&
            body.isNotEmpty &&
            utf8.encode(body).length <= groupLimit) {
      final point = publicPoint(signer), signature = _rawSignature(proof);
      if (point == null || signature == null) return null;
      try {
        if (!await reach(
          () => device.verifyRelease(point, Uint8List.fromList(utf8.encode('$statementPrefix$body')), signature),
        )) {
          return null;
        }
        final data = _object(body);
        if (data == null || !_valid(data)) return null;
        return GroupStatement._(envelope, data);
      } on ApiError {
        return null;
      }
    }
    return null;
  }

  static bool _valid(Json data) {
    if (data['issued'] case final int issued when issued >= 0 && issued <= 9007199254740991) {
      switch (data['type']) {
        case 'revoke':
          final keys = data['public_keys'];
          return data.length == 3 && keys is List && keys.isNotEmpty && keys.every((key) => publicPoint(key) != null);
        case 'admit':
          final peers = data['devices'], expires = data['expires'];
          if (data.length != 4 ||
              expires is! int ||
              expires <= unixNow ||
              expires <= issued ||
              expires - issued > admitSeconds ||
              issued > unixNow + 600 ||
              peers is! List ||
              peers.isEmpty) {
            return false;
          }
          final keys = <String>{};
          return peers.every(
            (entry) => entry is Json && entry.length == 3 && (GroupPeer.read(entry)?.keys.every(keys.add) ?? false),
          );
        case 'machine':
          return data.length == 5 && GroupMachine.read(data) != null;
      }
    }
    return false;
  }

  final Json envelope, data;
  String get signer => envelope['signer'] as String;
  String get fingerprint {
    final body = envelope['body'];
    return digest('$signer\n$body');
  }

  String get type => data['type'] as String;
  bool get expired => type == 'admit' && (data['expires'] as int) <= unixNow;
  int get issued => data['issued'] as int;

  static int order(GroupStatement a, GroupStatement b) {
    const rank = {'revoke': 0, 'admit': 1, 'machine': 2};
    final kind = rank[a.type]!.compareTo(rank[b.type]!);
    return kind != 0 ? kind : a.issued.compareTo(b.issued);
  }
}

/// No secret appears in a mailbox URL, even when a request fails.
class JoinLink {
  const JoinLink(this.k, {this.machine, this.url, this.peer});

  factory JoinLink.parse(String text, {bool scanned = false}) {
    try {
      final uri = Uri.parse(text.trim());
      final q = uri.queryParameters;
      final k = q['k'];
      if (uri.scheme == 'pitocore' &&
          uri.userInfo.isEmpty &&
          !uri.hasPort &&
          uri.path.isEmpty &&
          !uri.hasFragment &&
          k != null &&
          _secret.hasMatch(k) &&
          base64Url.encode(base64Url.decode('$k=')) == '$k=' &&
          uri.queryParametersAll.values.every((values) => values.length == 1)) {
        if (uri.host == 'join' && q.length == 3) {
          final url = groupOrigin(q['url']), id = q['machine_id'];
          if (url != null && id != null && _machineId.hasMatch(id)) return JoinLink(k, machine: id, url: url);
        }
        if (uri.host == 'new' && scanned && q.length == 4) {
          final peer = GroupPeer.read(q);
          if (peer != null) return JoinLink(k, peer: peer);
        }
      }
    } on FormatException {
      // URI parser errors may contain the secret.
    }
    throw const ApiError('bad_link');
  }

  final String k;
  final String? machine, url;
  final GroupPeer? peer;

  String get path {
    final hash = sha256.convert(base64Url.decode('$k='));
    return '/join/$hash';
  }

  String get text => Uri(
    scheme: 'pitocore',
    host: peer == null ? 'join' : 'new',
    queryParameters: {
      'k': k,
      if (peer == null) ...{
        'url': url!,
        'machine_id': machine!,
      } else
        for (final entry in peer!.toJson().entries) entry.key: entry.value as String,
    },
  ).toString();

  String _mac(String direction, String body) =>
      Hmac(sha256, utf8.encode(k)).convert(utf8.encode('$direction\n$body')).toString();

  Json seal(String direction, Json payload) {
    final body = jsonEncode(payload);
    if (utf8.encode(body).length > groupLimit) throw const ApiError('group_size');
    return {'body': body, 'mac': _mac(direction, body)};
  }

  Json open(String direction, Object? message) {
    if (message case {'body': final String body, 'mac': final String mac}
        when _hex.hasMatch(mac) && utf8.encode(body).length <= groupLimit) {
      final actual = _mac(direction, body);
      var difference = 0;
      for (var i = 0; i < actual.length; i++) {
        difference |= actual.codeUnitAt(i) ^ mac.codeUnitAt(i);
      }
      if (difference == 0) {
        final data = _object(body);
        if (data != null) return data;
      }
    }
    throw const ApiError('join_changed');
  }
}

Future<Json?> joinRequest(String origin, String method, String path, {Object? body}) async {
  final client = newClient()..connectionTimeout = const Duration(seconds: 3);
  try {
    final value = await reach(
      () => sendJson(
        client,
        method,
        Uri.parse('$origin/api/v1$path'),
        body: body,
        timeout: const Duration(seconds: 4),
      ).timeout(const Duration(seconds: 5)),
    );
    if (value == null || value is Json) return value as Json?;
    throw const ApiError('join_changed');
  } finally {
    client.close(force: true);
  }
}

/// Only online DNS peers belonging to the logged-in Tailscale user, never IP addresses.
List<String> tailnetOrigins(Json status) {
  final self = status['Self'], peers = status['Peer'];
  if (self is! Json || self['UserID'] is! int || self['UserID'] == 0 || peers is! Json) return [];
  return [
    for (final peer in peers.values.whereType<Json>())
      if (peer['Online'] == true && peer['UserID'] == self['UserID'])
        if (peer['DNSName'] case final String dns)
          for (final port in [443, 8443, 8445, 8446, 8447, 8448, 8449])
            if (groupOrigin('https://${dns.replaceFirst(RegExp(r'\.$'), '')}:$port') case final String origin) origin,
  ];
}

Future<List<String>> discoverJoinOrigins() async {
  if (!Platform.isWindows) return [];
  final programFiles = Platform.environment['ProgramW6432'] ?? Platform.environment['ProgramFiles'];
  if (programFiles == null || !RegExp(r'^[a-zA-Z]:\\').hasMatch(programFiles)) return [];
  Process? process;
  try {
    process = await Process.start('$programFiles\\Tailscale\\tailscale.exe', ['status', '--json'], runInShell: false);
    final output = utf8.decoder.bind(process.stdout).join();
    final errors = process.stderr.drain<void>();
    final results = await Future.wait<Object?>([process.exitCode, output, errors]).timeout(const Duration(seconds: 4));
    return results.first == 0 ? tailnetOrigins(_object(results[1] as String) ?? {}) : [];
  } on ProcessException {
    return [];
  } on TimeoutException {
    process?.kill();
    return [];
  } on FormatException {
    return [];
  }
}
