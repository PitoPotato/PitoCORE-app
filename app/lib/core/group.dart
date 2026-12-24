import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'api.dart';
import 'app_state.dart';
import 'group_protocol.dart';
import 'journal.dart';
import 'i18n.dart';

typedef OlderPairing = ({Machine machine, GroupPeer peer});
const _probeTimeout = Duration(seconds: 4);

class GroupIdentity {
  const GroupIdentity(this.alias, this.peer);

  final String alias;
  final GroupPeer peer;
  String get sessionKey => '$alias.session';
  String get unlockKey => '$alias.unlock';
  Json toJson() => {'alias': alias, ...peer.toJson()};
}

/// Durable group trust and delivery state. The mailbox secret lives only in a JoinLink.
class DeviceGroup {
  DeviceGroup(this.app, this.file);

  final AppState app;
  final File? file;
  final pins = <String, GroupPeer>{};
  final addedBy = <String, String>{};
  final rows = <String, List<Json>>{};
  final lastSeen = <String, int>{};
  final _identities = <String, GroupIdentity>{};
  final _localKeys = <String, Set<String>>{};
  final _revoked = <String>{};
  final _removed = <String, String>{};
  final _refused = <String, String>{};
  final _checking = <String, Timer>{};
  final _lastSync = <String, DateTime>{};
  final _legacy = <String>{};
  final _supported = <String>{};
  final _terminal = <String>{};
  final _announced = <String>{};
  final _rekeys = <String, ({String from, String to})>{};
  final _statements = <String, GroupStatement>{};
  final _delivery = <String, Map<String, bool>>{};
  final _sending = <String, Future<void>>{};
  final _syncing = <String>{};
  final _unlockPending = <String>{};
  String? _identityAlias;
  var _rotate = false;
  var _dirty = false;
  Future<void> _queue = Future.value();
  Future<void> _writing = Future.value();

  GroupIdentity? get current => _identities[_identityAlias];
  Future<void> get saved => _queue;
  bool refused(Machine machine) => _refused[machine.id] == machine.keyId;
  bool removed(Machine machine) => _removed[machine.id] == machine.keyId || refused(machine);
  bool oldCore(Machine machine) => _legacy.contains(machine.id);
  bool supports(Machine machine) => machine.share && _supported.contains(machine.id) && !removed(machine);
  Set<String> get ownKeys => {
    for (final identity in _identities.values) ...identity.peer.keys,
    for (final keys in _localKeys.values) ...keys,
  };

  bool _allowed(Api api) => supports(api.machine) && api.can('terminal') && groupOrigin(api.machine.url) != null;

  bool knownOffline(Machine machine) =>
      app.known.any((live) => live.api.machine == machine && live.problem?.code == 'offline');

  Future<List<OlderPairing>> olderPairings(GroupPeer peer) async {
    await _readOwnKeys();
    return _olderPairings(peer).toList();
  }

  Iterable<OlderPairing> _olderPairings(GroupPeer peer) sync* {
    final protected = {...ownKeys, ...peer.keys, for (final pin in pins.values) ...pin.keys};
    for (final machine in app.machines) {
      for (final row in rows[machine.id] ?? const <Json>[]) {
        if (row['id'] == machine.deviceId) continue;
        final other = GroupPeer.read(row);
        if (other != null && other.name == peer.name && !other.keys.any(protected.contains)) {
          yield (machine: machine, peer: other);
        }
      }
    }
  }

  Iterable<Machine> get uncheckedDevices => app.machines.where((m) => !supports(m) || !rows.containsKey(m.id));

  List<Machine> get eligible => app.machines
      .where(
        (machine) =>
            supports(machine) &&
            _terminal.contains(machine.id) &&
            _identities.containsKey(machine.keyId) &&
            groupOrigin(machine.url) != null,
      )
      .toList();

  Iterable<Machine> waitingFor(String key) {
    final changes = _statements.values
        .where(
          (s) =>
              !s.expired &&
              switch (s.type) {
                'admit' => groupRows(s.data['devices']).any((row) => row['public_key'] == key),
                'revoke' => (s.data['public_keys'] as List).contains(key),
                _ => false,
              },
        )
        .toList();
    return app.machines.where(
      (m) =>
          m.share &&
          !removed(m) &&
          changes.any((s) => !_delivery.containsKey(s.fingerprint) || !_delivery[s.fingerprint]!.containsKey(m.id)),
    );
  }

  Iterable<Machine> refusedFor(String key) => app.machines.where(
    (m) =>
        m.share &&
        _statements.values.any(
          (s) =>
              !s.expired &&
              _delivery[s.fingerprint]?[m.id] == false &&
              switch (s.type) {
                'admit' => groupRows(s.data['devices']).any((row) => row['public_key'] == key),
                'revoke' => (s.data['public_keys'] as List).contains(key),
                _ => false,
              },
        ),
  );

  Iterable<GroupPeer> get removedPeers => _removedPeers.values;
  final _removedPeers = <String, GroupPeer>{};

  Future<T> _run<T>(Future<T> Function() work) {
    final next = _queue.then((_) async {
      try {
        return await work();
      } finally {
        await _save();
      }
    });
    _queue = next.then<void>((_) {}, onError: (Object _) {});
    return next;
  }

  Future<void> load() async {
    final file = this.file;
    if (file == null) return;
    if (!await file.exists()) return;
    // A broken trust store cannot be treated as a fresh one.
    final data = jsonDecode(await file.readAsString()) as Json;
    _identityAlias = data['identity'] as String?;
    _rotate = data['rotate'] == true;
    for (final row in groupRows(data['identities'])) {
      final alias = row['alias'] as String;
      _identities[alias] = GroupIdentity(alias, GroupPeer.read(row)!);
    }
    for (final row in groupRows(data['pins'])) {
      final peer = GroupPeer.read(row)!;
      pins[peer.publicKey] = peer;
    }
    for (final row in groupRows(data['removed_peers'])) {
      final peer = GroupPeer.read(row)!;
      _removedPeers[peer.publicKey] = peer;
    }
    addedBy.addAll((data['added_by'] as Json? ?? {}).cast<String, String>());
    lastSeen.addAll((data['last_seen'] as Json? ?? {}).cast<String, int>());
    _revoked.addAll((data['revoked'] as List? ?? []).cast<String>());
    _removed.addAll((data['removed'] as Json? ?? {}).cast<String, String>());
    _refused.addAll((data['refused'] as Json? ?? {}).cast<String, String>());
    if (!data.containsKey('refused')) {
      // Older apps stored sign-in refusals as removals.
      for (final entry in _removed.entries.toList()) {
        final keys =
            _identities[entry.value]?.peer.keys ?? (data['local_keys'] as Json?)?[entry.value] as List? ?? const [];
        if (keys.any(_revoked.contains)) continue;
        _refused[entry.key] = entry.value;
        _removed.remove(entry.key);
      }
      _rotate = current?.peer.keys.any(_revoked.contains) == true;
      _dirty = true;
    }
    for (final entry in (data['device_lists'] as Json? ?? {}).entries) {
      rows[entry.key] = groupRows(entry.value);
    }
    for (final entry in (data['rekeys'] as Json? ?? {}).entries) {
      _rekeys[entry.key] = (from: entry.value['from'] as String, to: entry.value['to'] as String);
    }
    _legacy.addAll((data['legacy'] as List? ?? []).cast<String>());
    _supported.addAll(groupRows(data['machines']).map(GroupMachine.read).nonNulls.map((m) => m.id));
    _terminal.addAll((data['terminal'] as List? ?? []).cast<String>());
    _announced.addAll((data['announced'] as List? ?? []).cast<String>());
    for (final entry in (data['local_keys'] as Json? ?? {}).entries) {
      _localKeys[entry.key] = (entry.value as List).cast<String>().toSet();
    }
    for (final envelope in groupRows(data['statements'])) {
      final statement = GroupStatement.saved(envelope);
      if (!statement.expired) _statements[statement.fingerprint] = statement;
    }
    for (final entry in (data['delivery'] as Json? ?? {}).entries) {
      if (_statements.containsKey(entry.key)) _delivery[entry.key] = (entry.value as Json).cast<String, bool>();
    }
  }

  Future<void> _save() {
    final next = _writing.then((_) => _write());
    _writing = next.then<void>((_) {}, onError: (Object _) => _dirty = true);
    return next;
  }

  Future<void> _write() async {
    final file = this.file;
    if (!_dirty || file == null) return;
    _dirty = false;
    await file.parent.create(recursive: true);
    final next = File('${file.path}.new');
    await next.writeAsString(
      jsonEncode({
        'identity': _identityAlias,
        'rotate': _rotate,
        'identities': _identities.values.toList(),
        'pins': pins.values.toList(),
        'added_by': addedBy,
        'last_seen': lastSeen,
        'revoked': _revoked.toList(),
        'removed': _removed,
        'refused': _refused,
        'device_lists': {
          for (final m in app.machines)
            if (rows.containsKey(m.id)) m.id: rows[m.id],
        },
        'removed_peers': _removedPeers.values.toList(),
        'rekeys': {
          for (final entry in _rekeys.entries) entry.key: {'from': entry.value.from, 'to': entry.value.to},
        },
        'legacy': _legacy.toList(),
        'machines': [
          for (final m in app.machines)
            if (m.share && _supported.contains(m.id))
              GroupMachine(m.id, m.url, deviceName(m.name), waiting: m.awaiting),
        ],
        'announced': _announced.toList(),
        'terminal': _terminal.toList(),
        'local_keys': {for (final entry in _localKeys.entries) entry.key: entry.value.toList()},
        'statements': [for (final statement in _statements.values) statement.envelope],
        'delivery': _delivery,
      }),
      flush: true,
    );
    await next.rename(file.path);
  }

  void _changed() {
    _dirty = true;
    app.groupChanged();
  }

  Future<GroupIdentity> identity({String? machineId, Iterable<String> origins = const []}) => _run(() {
    final renew = app.machines.any(
      (m) => removed(m) && m.keyId == _identityAlias && (m.id == machineId || origins.contains(m.url)),
    );
    return _identity(renew: renew);
  });

  void revokedKey() {
    _rotate = true;
    machineListChanged();
  }

  Future<GroupIdentity> _identity({bool renew = false}) async {
    if (current case final identity? when !_rotate && !renew) return identity;
    final alias = 'identity-${joinSecret()}';
    try {
      final session = await reach(() => app.device.createKey('$alias.session', guarded: false));
      final unlock = await reach(() => app.device.createKey('$alias.unlock', guarded: true));
      final name = deviceName((await reach(app.device.info)).name);
      final identity = GroupIdentity(alias, GroupPeer(name, session, unlock));
      _identities[alias] = identity;
      _identityAlias = alias;
      _rotate = false;
      _changed();
      await _save();
      return identity;
    } on ApiError {
      await _deleteAlias(alias);
      rethrow;
    }
  }

  Future<void> _deleteAlias(String alias) async {
    if (_identities.containsKey(alias) || app.machines.any((m) => m.keyId == alias)) return;
    for (final part in ['session', 'unlock']) {
      try {
        await app.device.deleteKey('$alias.$part');
      } on Exception {
        // An absent key is already gone.
      }
    }
  }

  bool keepKeys(String alias) =>
      _identities.containsKey(alias) || _rekeys.values.any((pending) => pending.from == alias);

  void connected(Api api, {bool unlocked = false, bool fresh = false}) {
    if (!app.hasMachine(api.machine) || !api.machine.share || removed(api.machine)) return;
    final id = api.machine.id;
    final last = _lastSync[id];
    if (!unlocked && !fresh && last != null && DateTime.now().difference(last) < const Duration(minutes: 5)) return;
    if (!_syncing.add(id)) {
      if (unlocked) _unlockPending.add(id);
      return;
    }
    _lastSync[id] = DateTime.now();
    unawaited(
      sync(api, rekey: unlocked || !api.device.asks)
          .catchError((Object _) {
            Journal.add('Device group sync failed');
          })
          .whenComplete(() {
            _syncing.remove(id);
            if (_unlockPending.remove(id) && api.unlocked.value) connected(api, unlocked: true);
          }),
    );
  }

  void paired(Api api) {
    unawaited(
      _run(() async {
        if (await _readGroup(api) == null || !_allowed(api)) return;
        final identity = _identities[api.machine.keyId];
        if (identity == null) return;
        try {
          await _publish(api, identity, ask: false);
        } on ApiError catch (error) {
          if (!api.device.asks || error.code == 'offline') return;
          await _publish(api, identity, ask: true);
        }
      }).catchError((Object _) => Journal.add('Publishing a paired machine failed')),
    );
  }

  void machineListChanged() {
    unawaited(
      _run(() async {
        _dirty = true;
      }).catchError((Object _) => Journal.add('Saving device group failed')),
    );
  }

  void lost(Api api) {
    final machine = api.machine;
    if (machine.awaiting || removed(machine) || _checking.containsKey(machine.id)) return;
    _checkSignIn(api, machine.keyId, 1);
  }

  void _checkSignIn(Api api, String alias, int attempt) {
    final machine = api.machine;
    _checking[machine.id] = Timer(Duration(seconds: attempt == 1 ? 0 : 10), () {
      unawaited(
        _run(() async {
          if (!app.hasMachine(machine) || machine.keyId != alias || removed(machine)) {
            _checking.remove(machine.id);
            return;
          }
          try {
            if (_rekeys.containsKey(machine.id)) {
              await _recover(api);
            } else {
              await api.signIn();
            }
          } on ApiError catch (error) {
            if (error.code == 'sign_in_failed' &&
                app.hasMachine(machine) &&
                machine.keyId == alias &&
                !removed(machine)) {
              if (attempt < 3) {
                _checkSignIn(api, alias, attempt + 1);
                return;
              }
              _refused[machine.id] = alias;
              app.markDeviceRemoved(machine);
              _changed();
            }
          }
          _checking.remove(machine.id);
        }).catchError((Object _) {
          _checking.remove(machine.id);
          Journal.add('Device group sign-in recovery failed');
        }),
      );
    });
  }

  Future<void> retry(Machine machine) => _run(() async {
    if (!app.hasMachine(machine) || !refused(machine) || _removed[machine.id] == machine.keyId) return;
    final api = app.liveOf(machine).api;
    api.allowSignIn();
    try {
      if (_rekeys.containsKey(machine.id)) {
        if (!await _recover(api)) throw const ApiError('offline');
      } else {
        await api.signIn();
      }
    } on Exception {
      if (app.hasMachine(machine)) api.removed();
      rethrow;
    }
    if (!app.hasMachine(machine)) return;
    _refused.remove(machine.id);
    app.resumeDevice(machine);
    _changed();
  });

  void dispose() {
    for (final timer in _checking.values) {
      timer.cancel();
    }
    _checking.clear();
  }

  void _markRemoved(Machine machine) {
    if (_removed[machine.id] == machine.keyId) return;
    _checking.remove(machine.id)?.cancel();
    _refused.remove(machine.id);
    _removed[machine.id] = machine.keyId;
    app.markDeviceRemoved(machine);
    _changed();
  }

  Future<void> _readOwnKeys() async {
    for (final machine in app.machines.toList()) {
      final alias = machine.keyId;
      if (_identities.containsKey(alias) || _localKeys.containsKey(alias)) continue;
      final keys = <String>{};
      for (final part in ['session', 'unlock']) {
        final key = await reach(() => app.device.publicKey('$alias.$part'));
        if (key != null) keys.add(key);
      }
      _localKeys[alias] = keys;
      _dirty = true;
    }
  }

  void _pin(GroupPeer peer, {String? signer}) {
    final matches = pins.values.any((p) => p.keys.any(peer.keys.contains));
    if (matches || peer.keys.any(_revoked.contains) || peer.keys.any(ownKeys.contains)) return;
    pins[peer.publicKey] = peer;
    if (signer != null) addedBy[peer.publicKey] = signer;
    _changed();
  }

  void _apply(GroupStatement statement, {bool addMachines = true}) {
    final data = statement.data;
    switch (statement.type) {
      case 'revoke':
        final keys = (data['public_keys'] as List).cast<String>().toSet();
        for (final peer in pins.values.toList()) {
          if (!peer.keys.any(keys.contains)) continue;
          keys.addAll(peer.keys);
          _removedPeers[peer.publicKey] = peer;
          pins.remove(peer.publicKey);
        }
        _revoked.addAll(keys);
        if (current?.peer.keys.any(keys.contains) == true) _rotate = true;
        for (final machine in app.machines) {
          final own = _identities[machine.keyId]?.peer.keys ?? _localKeys[machine.keyId] ?? const <String>[];
          if (own.any(keys.contains)) _markRemoved(machine);
        }
      case 'admit':
        for (final row in groupRows(data['devices'])) {
          _pin(GroupPeer.read(row)!, signer: statement.signer);
        }
      case 'machine':
        final identity = current;
        if (addMachines && identity != null && !_rotate) {
          final machine = GroupMachine.read(data)!;
          _attach(machine, identity, waiting: true);
        }
    }
    _statements[statement.fingerprint] = statement;
    _changed();
  }

  void _attach(GroupMachine remote, GroupIdentity identity, {required bool waiting, bool replaceRemoved = false}) {
    final old = app.machineOf(remote.id);
    if (old != null && (!replaceRemoved || !removed(old) || old.url != remote.url)) return;
    final machine = Machine(
      id: remote.id,
      url: remote.url,
      deviceId: admittedId(identity.peer.publicKey),
      keyId: identity.alias,
      name: remote.name,
      awaiting: waiting,
    );
    _announced.add(remote.id);
    _supported.add(remote.id);
    _removed.remove(remote.id);
    _refused.remove(remote.id);
    app.attachGroupMachine(machine);
    _changed();
  }

  Future<Json?> _readGroup(Api api, {Duration? timeout}) async {
    final machine = api.machine;
    if (removed(machine) || !machine.share) return null;
    try {
      final request = api.get('/group', ask: false);
      final data = timeout == null ? await request : await reach(() => request.timeout(timeout));
      if (_legacy.remove(machine.id)) _changed();
      if (_supported.add(machine.id)) _changed();
      if (api.can('terminal') ? _terminal.add(machine.id) : _terminal.remove(machine.id)) _changed();
      if (machine.awaiting) {
        machine.awaiting = false;
        unawaited(app.saveMachines().catchError((Object _) {}));
      }
      final devices = groupRows(data['devices']);
      for (final row in devices) {
        if (row case {'public_key': final String key, 'seen': final num seen}
            when seen.toInt() > (lastSeen[key] ?? 0) && seen <= unixNow + 600 && publicPoint(key) != null) {
          lastSeen[key] = seen.toInt();
          _dirty = true;
        }
      }
      if (jsonEncode(rows[machine.id]) != jsonEncode(devices)) {
        rows[machine.id] = devices;
        _changed();
      }
      return data;
    } on ApiError catch (error) {
      if (error.status == 404) {
        _supported.remove(machine.id);
        if (_legacy.add(machine.id)) _changed();
      } else if (error.code == 'sign_in_failed' && !machine.awaiting) {
        lost(api);
      } else if (!const {'offline', 'busy', 'sign_in_failed', 'signed_out'}.contains(error.code)) {
        rethrow;
      }
    }
    return null;
  }

  Future<void> sync(Api api, {bool rekey = false}) => _run(() async {
    if (!app.hasMachine(api.machine) || !api.machine.share) return;
    try {
      if (_rekeys.containsKey(api.machine.id) && !await _recover(api)) return;
    } on ApiError catch (error) {
      if (error.code != 'sign_in_failed') rethrow;
      lost(api);
      return;
    }
    final value = await _readGroup(api);
    if (value == null || !app.hasMachine(api.machine)) return;
    await _receive(api.machine.id, groupRows(value['statements']));
    if (removed(api.machine)) return;
    await _send(api);
    if (rekey && !_rotate && _allowed(api)) {
      final identity = await _identity();
      if (api.machine.keyId != identity.alias) {
        if (api.device.asks && !api.unlocked.value) return;
        await _rekey(api, identity, ask: true);
      } else if (api.device.asks && !api.unlocked.value) {
        return;
      }
      if (api.machine.keyId == identity.alias) await _publish(api, identity, ask: !api.device.asks);
    }
  });

  Future<void> _receive(String source, List<Json> envelopes) async {
    await _readOwnKeys();
    final candidates = <String, Json>{};
    for (final envelope in envelopes) {
      if (envelope case {'signer': final String signer, 'body': final String body}
          when body.length <= groupLimit && signer.length <= 256) {
        final id = digest('$signer\n$body');
        if (_statements[id] case final known? when known.envelope['signature'] == envelope['signature']) {
          _delivered(id, source, true);
        } else {
          candidates[id] = envelope;
        }
      }
    }
    while (candidates.isNotEmpty) {
      final trusted = {
        for (final peer in pins.values) peer.unlockKey,
        for (final identity in _identities.values) identity.peer.unlockKey,
      }..removeAll(_revoked);
      final verified = <GroupStatement>[];
      for (final entry in candidates.entries.toList()) {
        if (!trusted.contains(entry.value['signer'])) continue;
        candidates.remove(entry.key);
        final statement = await GroupStatement.verify(app.device, entry.value, trusted);
        if (statement != null) verified.add(statement);
      }
      if (verified.isEmpty) break;
      verified.sort(GroupStatement.order);
      for (final statement in verified) {
        if (_revoked.contains(statement.signer)) continue;
        _apply(statement);
        _delivered(statement.fingerprint, source, true);
      }
    }
  }

  void _delivered(String statement, String machine, bool accepted) {
    final result = _delivery.putIfAbsent(statement, () => {});
    if (result[machine] == accepted) return;
    result[machine] = accepted;
    _changed();
  }

  Future<void> _send(Api api, {Duration? timeout}) => _sending.putIfAbsent(
    api.machine.id,
    () => _deliver(api, timeout: timeout).whenComplete(() {
      _sending.remove(api.machine.id);
    }),
  );

  Future<void> _deliver(Api api, {Duration? timeout}) async {
    final statements = _statements.values.where((s) => !s.expired).toList()..sort(GroupStatement.order);
    for (final statement in statements) {
      if (removed(api.machine) || !app.hasMachine(api.machine)) return;
      if (_delivery[statement.fingerprint]?.containsKey(api.machine.id) ?? false) continue;
      if (statement.type != 'revoke' && _revoked.contains(statement.signer)) continue;
      // An old pairing cannot authorize statements made with this app's new identity.
      if (_identities.values.any((i) => i.peer.unlockKey == statement.signer) &&
          _identities[api.machine.keyId]?.peer.unlockKey != statement.signer &&
          !(rows[api.machine.id] ?? []).any((row) => row['unlock_key'] == statement.signer)) {
        continue;
      }
      try {
        final post = api.call('POST', '/group', body: statement.envelope, ask: false);
        await (timeout == null ? post : reach(() => post.timeout(timeout)));
        _delivered(statement.fingerprint, api.machine.id, true);
      } on ApiError catch (error) {
        if (error.code == 'sign_in_failed') {
          lost(api);
          return;
        }
        if (const {400, 403, 404, 409, 413}.contains(error.status)) {
          _delivered(statement.fingerprint, api.machine.id, false);
        } else if (error.code == 'offline') {
          return;
        }
      }
    }
  }

  Future<GroupStatement> _sign(GroupIdentity identity, Json data, {required bool ask}) async {
    final body = jsonEncode(data);
    if (utf8.encode(body).length > groupLimit) throw const ApiError('group_size');
    final signature = await reach(
      () => app.device.sign(
        identity.unlockKey,
        '$statementPrefix$body',
        reason: ask && app.device.asks ? tr('Confirm device changes') : null,
      ),
    );
    return GroupStatement.saved({'signer': identity.peer.unlockKey, 'body': body, 'signature': signature});
  }

  Future<GroupStatement> _admit(GroupIdentity identity, List<GroupPeer> peers, {required bool ask}) {
    final now = unixNow;
    return _sign(identity, {
      'type': 'admit',
      'issued': now,
      'expires': now + admitSeconds,
      'devices': [for (final peer in peers) peer.toJson()],
    }, ask: ask);
  }

  Future<void> _publish(Api api, GroupIdentity identity, {required bool ask, String? justAdmitted}) async {
    final machine = api.machine;
    final url = groupOrigin(machine.url);
    if (url == null || _announced.contains(machine.id) || !_allowed(api)) return;
    // Ensure this machine has the current groups' devices before announcing it elsewhere.
    final peers = pins.values
        .where(
          (peer) =>
              peer.publicKey != justAdmitted &&
              !(rows[machine.id] ?? []).any(
                (row) => row['public_key'] == peer.publicKey && row['unlock_key'] == peer.unlockKey,
              ),
        )
        .toList();
    if (peers.isNotEmpty) {
      final admission = await _admit(identity, peers, ask: ask);
      _apply(admission);
      await _save();
      await _send(api);
      if (_delivery[admission.fingerprint]?[machine.id] != true) return;
    }
    final statement = await _sign(identity, {
      'type': 'machine',
      'issued': unixNow,
      ...GroupMachine(machine.id, url, deviceName(machine.name)).toJson(),
    }, ask: ask && peers.isEmpty);
    _apply(statement, addMachines: false);
    _announced.add(machine.id);
    await _save();
    await Future.wait([
      _send(api),
      for (final other in app.machines.toList())
        if (other.id != machine.id && supports(other) && !knownOffline(other)) _send(app.liveOf(other).api),
    ]);
  }

  Future<void> _rekey(Api api, GroupIdentity identity, {required bool ask, bool duringApproval = false}) async {
    final machine = api.machine;
    if (!app.hasMachine(machine) || removed(machine) || machine.keyId == identity.alias) return;
    final message = 'pitocore/v1/rekey/${machine.id}/${machine.deviceId}';
    final proof = await reach(
      () => app.device.sign(
        identity.unlockKey,
        message,
        reason: ask && app.device.asks ? tr('Use the same key across machines') : null,
      ),
    );
    final body = {
      'public_key': identity.peer.publicKey,
      'unlock_key': identity.peer.unlockKey,
      'signature': await reach(() => app.device.sign(identity.sessionKey, message)),
      'unlock_signature': proof,
    };
    _rekeys[machine.id] = (from: machine.keyId, to: identity.alias);
    _dirty = true;
    await _save();
    try {
      final put = api.call('PUT', '/devices/me/keys', body: body, ask: false);
      await (duringApproval ? reach(() => put.timeout(_probeTimeout)) : put);
    } on ApiError catch (error) {
      if (const {400, 403, 404, 405, 409}.contains(error.status)) {
        if (error.code == 'revoked_key' && identity.alias == _identityAlias) revokedKey();
        _rekeys.remove(machine.id);
        _dirty = true;
        rethrow;
      }
      if (duringApproval) return; // Leave the saved rekey for recovery on reconnect.
      try {
        await _recover(api);
      } on ApiError catch (error) {
        if (error.code != 'sign_in_failed') rethrow;
        lost(api);
      }
      return;
    }
    await _finishRekey(api, timeout: duringApproval ? _probeTimeout : null);
  }

  Future<bool> _recover(Api api) async {
    final machine = api.machine;
    final pending = _rekeys[machine.id]!;
    if (machine.keyId == pending.to) {
      await _finishRekey(api);
      return true;
    }
    if (machine.keyId != pending.from) {
      _rekeys.remove(machine.id);
      _dirty = true;
      return true;
    }
    final candidate = app.connect(
      Machine(id: machine.id, url: machine.url, name: machine.name, deviceId: machine.deviceId, keyId: pending.to),
      app.device,
    );
    try {
      await candidate.signIn();
    } on ApiError catch (error) {
      if (error.code != 'sign_in_failed') return false;
      try {
        await api.signIn();
      } on ApiError catch (old) {
        if (old.code != 'sign_in_failed') return false;
        rethrow;
      }
      _rekeys.remove(machine.id);
      _dirty = true;
      return true;
    } finally {
      candidate.close();
    }
    await _finishRekey(api);
    return true;
  }

  Future<void> _finishRekey(Api api, {Duration? timeout}) async {
    final machine = api.machine, pending = _rekeys[api.machine.id]!;
    if (!app.hasMachine(machine)) return;
    if (machine.keyId != pending.to) await api.useKeys(pending.to);
    await app.saveMachines();
    _rekeys.remove(machine.id);
    _changed();
    await _save();
    try {
      final signIn = api.signIn();
      await (timeout == null ? signIn : reach(() => signIn.timeout(timeout)));
    } finally {
      await _deleteAlias(pending.from);
    }
  }

  Future<bool> canOpenMailbox(Api api) => _run(() => _mailboxAvailable(api));

  Future<bool> _mailboxAvailable(Api api) async {
    try {
      return !knownOffline(api.machine) && await _readGroup(api, timeout: _probeTimeout) != null && _allowed(api);
    } on ApiError {
      return false;
    }
  }

  Future<JoinLink> openMailbox(Api api) async => (await openReachableMailbox([api])).$2;

  Future<(Api, JoinLink)> openReachableMailbox(List<Api> apis) => _run(() async {
    final reachable = await Future.wait(apis.map((api) async => await _mailboxAvailable(api) ? api : null));
    final api = reachable.nonNulls.firstOrNull;
    if (api == null) throw const ApiError('group_unavailable');
    final machine = api.machine;
    final link = JoinLink(joinSecret(), machine: machine.id, url: groupOrigin(machine.url));
    await api.call('PUT', link.path);
    return (api, link);
  });

  /// The caller has shown the recipient and received an explicit approval.
  Future<void> approve(JoinLink link, GroupPeer recipient, {Api? mailbox}) => _run(() async {
    final apis = [
      for (final machine in app.machines)
        if (machine.share && !removed(machine) && (!knownOffline(machine) || mailbox?.machine == machine))
          app.liveOf(machine).api,
    ];
    final found = await Future.wait(
      apis.map((api) async {
        if (_rekeys.containsKey(api.machine.id)) return null;
        final data = await _readGroup(api, timeout: _probeTimeout);
        return data != null && _allowed(api) ? (api, data) : null;
      }),
    );
    for (final (api, data) in found.nonNulls) {
      await _receive(api.machine.id, groupRows(data['statements']));
    }
    final online = [
      for (final (api, _) in found.nonNulls)
        if (!removed(api.machine)) api,
    ];
    await _readOwnKeys();
    if (recipient.keys.any(ownKeys.contains) || recipient.keys.any(_revoked.contains)) {
      throw const ApiError('join_changed');
    }
    if (_rotate) throw const ApiError('group_unavailable');
    final identity = await _identity();
    bool needsRekey(Api api) => api.machine.keyId != identity.alias;
    if (online.isEmpty || mailbox != null && !online.contains(mailbox)) throw const ApiError('group_unavailable');
    final locked = online
        .where((api) => needsRekey(api) && !api.unlocked.value && !_identities.containsKey(api.machine.keyId))
        .toList();
    final chosen = mailbox != null && locked.contains(mailbox)
        ? mailbox
        : locked.length == online.length
        ? locked.first
        : null;
    if (app.device.asks && chosen != null) await chosen.unlock();
    final admission = await _admit(identity, [recipient], ask: true);
    if (app.device.asks) {
      await Future.wait(
        online.where((api) => needsRekey(api) && _identities.containsKey(api.machine.keyId) && !api.unlocked.value).map(
          (api) async {
            try {
              await reach(() => api.reuseUnlock().timeout(_probeTimeout));
            } on ApiError {
              // An older pairing may still need its own unlock.
            }
          },
        ),
      );
    }
    final rekey = online.where((api) => needsRekey(api) && (api.unlocked.value || !app.device.asks)).toList();
    await Future.wait(
      rekey.map((api) async {
        try {
          await _rekey(api, identity, ask: false, duringApproval: true);
        } on ApiError {
          // A locked or unreachable machine can catch up on its next unlock.
        }
      }),
    );
    final ready = online.where((api) => api.machine.keyId == identity.alias).toList();
    if (ready.isEmpty || mailbox != null && !ready.contains(mailbox)) throw const ApiError('group_unavailable');
    _apply(admission);
    await _save();
    await Future.wait(ready.map((api) => _send(api, timeout: _probeTimeout)));
    final accepted = ready.where((api) => _delivery[admission.fingerprint]?[api.machine.id] == true).toList();
    final targets = mailbox == null ? accepted : [if (accepted.contains(mailbox)) mailbox];
    if (targets.isEmpty) throw const ApiError('group_unavailable');
    final payload = link.seal('reply', {
      'recipient': recipient.toJson(),
      'approver': identity.peer.toJson(),
      'pins': pins.values.where((p) => p.publicKey != recipient.publicKey).toList(),
      'added_by': addedBy,
      'revoked': _revoked.toList(),
      'machines': [
        for (final machine in eligible)
          if (machine.keyId == identity.alias && _delivery[admission.fingerprint]?[machine.id] != false)
            GroupMachine(
              machine.id,
              machine.url,
              deviceName(machine.name),
              waiting: _delivery[admission.fingerprint]?[machine.id] != true,
            ).toJson(),
      ],
    });
    final published = await Future.wait(
      targets.map((api) async {
        try {
          Future<void> reply() async {
            if (!api.unlocked.value) await api.reuseUnlock();
            try {
              await api.call('PUT', link.path, body: payload, ask: false);
            } on ApiError catch (error) {
              if (error.code != 'locked') rethrow;
              await api.reuseUnlock();
              await api.call('PUT', link.path, body: payload, ask: false);
            }
          }

          await reach(() => reply().timeout(_probeTimeout));
          return true;
        } on ApiError {
          return false;
        }
      }),
    );
    if (!published.contains(true)) throw const ApiError('group_unavailable');
    // Existing devices learn about legacy machines as they are migrated.
    unawaited(
      _run(() async {
        await Future.wait(
          accepted.map((api) async {
            try {
              await _publish(api, identity, ask: false, justAdmitted: recipient.publicKey);
            } on ApiError {
              // The next unlocked connection can publish it.
            }
          }),
        );
      }).catchError((Object _) => Journal.add('Publishing approved machines failed')),
    );
  });

  Future<List<Machine>> acceptReply(JoinLink link, Object? message, GroupIdentity identity) => _run(() async {
    final data = link.open('reply', message);
    final recipient = GroupPeer.read(data['recipient']), approver = GroupPeer.read(data['approver']);
    final rawMachines = data['machines'], rawPins = data['pins'], revoked = data['revoked'];
    if (recipient?.publicKey != identity.peer.publicKey ||
        recipient?.unlockKey != identity.peer.unlockKey ||
        approver == null ||
        rawMachines is! List ||
        rawMachines.isEmpty ||
        rawPins is! List ||
        revoked is! List ||
        !revoked.every((key) => publicPoint(key) != null)) {
      throw const ApiError('join_changed');
    }
    final machines = rawMachines.map(GroupMachine.read).toList(), peers = rawPins.map(GroupPeer.read).toList();
    if (machines.contains(null) ||
        peers.contains(null) ||
        link.machine != null && !machines.nonNulls.any((m) => m.id == link.machine && m.url == link.url)) {
      throw const ApiError('join_changed');
    }
    await _readOwnKeys();
    if (approver.keys.any(ownKeys.contains) ||
        approver.keys.any(_revoked.contains) ||
        approver.keys.any(revoked.contains) ||
        identity.peer.keys.any(revoked.contains) ||
        identity.alias != _identityAlias ||
        _rotate) {
      throw const ApiError('join_changed');
    }
    // This list filters new pins. Only a signed revoke may remove an existing one.
    final pinned = pins.values.expand((peer) => peer.keys).toSet();
    _revoked.addAll(revoked.cast<String>().where((key) => !pinned.contains(key) && !ownKeys.contains(key)));
    _pin(approver);
    for (final peer in peers.nonNulls) {
      final provenance = data['added_by'];
      final signer = provenance is Json ? provenance[peer.publicKey] : null;
      if (!peer.keys.any(revoked.contains)) _pin(peer, signer: signer is String ? signer : null);
    }
    for (final machine in machines.nonNulls) {
      _attach(machine, identity, waiting: machine.waiting, replaceRemoved: true);
    }
    _changed();
    return [for (final machine in machines.nonNulls) ?app.machineOf(machine.id)];
  });

  Future<void> removePeer(GroupPeer peer, {List<OlderPairing> older = const []}) => _run(() async {
    await _readOwnKeys();
    if (peer.keys.any(ownKeys.contains)) throw const ApiError('group_unavailable');
    final identity = current;
    if (identity == null || _rotate || !eligible.any((m) => m.keyId == identity.alias)) {
      throw const ApiError('group_unavailable');
    }
    final keys = {...peer.keys};
    for (final entry in _olderPairings(peer)) {
      if (older.any(
        (selected) =>
            selected.machine == entry.machine &&
            selected.peer.publicKey == entry.peer.publicKey &&
            selected.peer.unlockKey == entry.peer.unlockKey,
      )) {
        keys.addAll(entry.peer.keys);
      }
    }
    final statement = await _sign(identity, {
      'type': 'revoke',
      'issued': unixNow,
      'public_keys': keys.toList(),
    }, ask: true);
    _removedPeers[peer.publicKey] = peer;
    _apply(statement);
    await _save();
    await Future.wait([
      for (final machine in app.machines)
        if (supports(machine)) _send(app.liveOf(machine).api),
    ]);
  });

  Future<void> removeLocal(Machine machine, String id) => _run(() async {
    if (machine.deviceId == id) throw const ApiError('group_unavailable');
    final api = app.liveOf(machine).api;
    await api.call('DELETE', '/devices/${segment(id)}');
    await api.signIn();
    await _readGroup(api);
  });
}
