import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pitocore/core/api.dart';
import 'package:pitocore/core/app_state.dart';
import 'package:pitocore/core/device.dart';
import 'package:pitocore/core/group_protocol.dart';

import 'fakes.dart' show FakeApi, FakeDevice, NoFile;

String _key(String name) {
  final hash = sha256.convert(utf8.encode(name)).bytes;
  return base64.encode(publicKeyDer([...hash, ...hash]));
}

String _proof(String key, String message) {
  final hash = sha256.convert(utf8.encode('$key\n$message')).bytes;
  return base64.encode(signatureDer([...hash, ...hash]));
}

GroupPeer _peer(String name) => GroupPeer(name, _key('$name-session'), _key('$name-unlock'));

Json _statement(GroupPeer signer, Json data) {
  final body = jsonEncode(data);
  return {'body': body, 'signer': signer.unlockKey, 'signature': _proof(signer.unlockKey, '$statementPrefix$body')};
}

class _Device extends FakeDevice {
  final keys = <String, String>{};
  var verifications = 0;

  @override
  Future<String> createKey(String name, {required bool guarded}) async => keys[name] = _key(name);

  @override
  Future<String?> publicKey(String name) async => keys[name];

  @override
  Future<String> sign(String name, String message, {String? reason}) async {
    await super.sign(name, message, reason: reason);
    return _proof(keys[name] ?? _key(name), message);
  }

  @override
  Future<bool> verifyRelease(Uint8List point, Uint8List data, Uint8List signature) async {
    verifications++;
    return _proof(base64.encode(publicKeyDer(point)), utf8.decode(data)) == base64.encode(signatureDer(signature));
  }
}

class _Core {
  final statements = <Json>[];
  final attempts = <String>[];
  final signIns = <String>[];
  final replies = <Json>[];
  List<Json> rows = [];
  Completer<void>? groupGate;
  String? alias;
  var online = true, legacy = false, loseRekey = false, rejectAdmit = false, refuseBothAfterRekey = false;
  int rekeys = 0;
}

class _GroupApi extends FakeApi {
  _GroupApi(super.machine, _Device super.device, this.core);

  final _Core core;

  @override
  Future<void> signIn() async {
    core.signIns.add(machine.keyId);
    if (!core.online) throw const ApiError('offline');
    if (core.alias != null && core.alias != machine.keyId) throw const ApiError('sign_in_failed', '', 401);
    unlocked.value = !device.asks;
  }

  @override
  Future<void> unlock() async {
    await device.sign(machine.unlockKey, 'fake unlock', reason: 'Unlock');
    unlocked.value = true;
  }

  @override
  Future<void> reuseUnlock() async {
    await device.sign(machine.unlockKey, 'fake unlock');
    unlocked.value = true;
  }

  @override
  Future<dynamic> call(String method, String path, {Map<String, String>? query, Object? body, bool ask = true}) async {
    calls.add((method, path, body));
    if (!core.online) throw const ApiError('offline');
    if (core.alias != null && core.alias != machine.keyId) throw const ApiError('sign_in_failed', '', 401);
    if (method == 'GET' && path == '/group') {
      await core.groupGate?.future;
      if (core.legacy) throw const ApiError('not_found', '', 404);
      return {
        'statements': [...core.statements],
        'devices': [...core.rows],
      };
    }
    if (method == 'POST' && path == '/group') {
      final envelope = body as Json;
      final data = jsonDecode(envelope['body'] as String) as Json;
      final type = data['type'] as String;
      core.attempts.add(type == 'revoke' ? 'revoke ${data['issued']}' : type);
      if (type == 'admit' && core.rejectAdmit) throw const ApiError('not_permitted', '', 403);
      core.statements.add(envelope);
    }
    if (method == 'PUT' && path == '/devices/me/keys') {
      core.rekeys++;
      final key = (body as Json)['public_key'];
      final alias = (device as _Device).keys.entries.singleWhere((e) => e.value == key).key;
      core.alias = alias.substring(0, alias.lastIndexOf('.'));
      if (core.refuseBothAfterRekey) core.alias = 'unrecognized';
      if (core.loseRekey) throw const ApiError('offline');
      return {'device_id': machine.deviceId};
    }
    if (method == 'PUT' && path.startsWith('/join/')) {
      if (!unlocked.value && !ask) throw const ApiError('locked', '', 403);
      if (body is Json) core.replies.add(body);
    }
    return null;
  }
}

Machine _machine(String letter, {String key = 'old'}) => Machine(
  id: letter * 32,
  url: 'https://$letter.example.test',
  deviceId: 'old-$letter',
  keyId: key,
  name: 'Orchard $letter',
);

const _secret = 'AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA';

JoinLink _link(Machine machine) => JoinLink(_secret, machine: machine.id, url: machine.url);

Json _reply(JoinLink link, GroupPeer recipient, GroupPeer approver, List<Machine> machines) => link.seal('reply', {
  'recipient': recipient.toJson(),
  'approver': approver.toJson(),
  'pins': [],
  'revoked': [],
  'machines': [for (final m in machines) GroupMachine(m.id, m.url, m.name).toJson()],
});

Future<void> _pin(AppState app, GroupPeer approver) async {
  final identity = await app.group.identity(), link = _link(app.machines.first);
  await app.group.acceptReply(link, _reply(link, identity.peer, approver, app.machines), identity);
}

void main() {
  late Directory dir;
  late _Device device;
  late AppState app;
  late Map<String, _Core> cores;
  late _GroupApi Function(Machine) api;
  setUp(() async {
    dir = await Directory.systemTemp.createTemp('pitocore-group-test-');
    device = _Device();
    cores = {};
    api = (machine) => _GroupApi(machine, device, cores.putIfAbsent(machine.id, _Core.new));
    app = AppState(
      device,
      File.fromUri(dir.uri.resolve('app.json')),
      dir.path,
      groupFile: File.fromUri(dir.uri.resolve('group.json')),
      connect: (machine, _) => api(machine),
    );
    app.setActive(false);
    addTearDown(() async {
      await app.saved;
      app.dispose();
      await dir.delete(recursive: true);
    });
  });

  test('mailbox MAC authenticates the exact request and reply strings', () async {
    final machine = _machine('a');
    app.machines.add(machine);
    final link = _link(machine), identity = await app.group.identity(), remote = _peer('Phone');
    final reply = _reply(link, identity.peer, remote, [machine]);
    final address = {...reply, 'body': (reply['body'] as String).replaceFirst('a.example.test', 'b.example.test')};
    final key = {...reply, 'body': (reply['body'] as String).replaceFirst(remote.publicKey, _peer('Other').publicKey)};
    await expectLater(app.group.acceptReply(link, address, identity), throwsA(isA<ApiError>()));
    await expectLater(app.group.acceptReply(link, key, identity), throwsA(isA<ApiError>()));
    expect(app.group.pins, isEmpty);
    expect(app.machines.single.url, machine.url);
    final request = link.seal('request', remote.toJson());
    expect(link.open('request', request), remote.toJson());
    expect(() => link.open('reply', request), throwsA(isA<ApiError>()));
    expect(
      link.seal('request', {'name': 'Test'})['mac'],
      'fde960519e88fac68b3cb38af8d97d23f8c41bae90b4e56f790a579f22f1d3b4',
    );
    expect(link.path, '/join/${sha256.convert(List.filled(32, 0))}');
    expect((request['mac'] as String).length, 64);
    final file = await File.fromUri(dir.uri.resolve('group.json')).readAsString();
    expect(file, isNot(contains(link.k)));
  });

  test('new links are accepted only from the in-app scanner', () {
    final peer = _peer('PC');
    final text = JoinLink(_secret, peer: peer).text;
    expect(() => JoinLink.parse(text), throwsA(isA<ApiError>()));
    expect(JoinLink.parse(text, scanned: true).peer!.publicKey, peer.publicKey);
  });

  test('discovery uses only online peers of the same user on the documented ports', () {
    expect(
      tailnetOrigins({
        'Self': {'UserID': 1},
        'Peer': {
          'a': {'Online': true, 'UserID': 1, 'DNSName': 'a.example.test.'},
          'b': {'Online': false, 'UserID': 1, 'DNSName': 'b.example.test.'},
          'c': {'Online': true, 'UserID': 2, 'DNSName': 'c.example.test.'},
        },
      }),
      [
        'https://a.example.test',
        for (final port in [8443, 8445, 8446, 8447, 8448, 8449]) 'https://a.example.test:$port',
      ],
    );
  });

  test('a pinned statement cannot change a known address and an unpinned one cannot add a machine', () async {
    final machine = _machine('a'), client = api(machine);
    app.machines.add(machine);
    final trusted = _peer('Phone'), stranger = _peer('Stranger');
    await _pin(app, trusted);
    final unknown = _machine('b');
    client.core.statements.addAll([
      _statement(stranger, {
        'type': 'machine',
        'issued': unixNow,
        ...GroupMachine(unknown.id, unknown.url, 'Cedar PC').toJson(),
      }),
      _statement(trusted, {
        'type': 'machine',
        'issued': unixNow,
        ...GroupMachine(machine.id, unknown.url, 'Changed').toJson(),
      }),
      {
        ..._statement(trusted, {
          'type': 'machine',
          'issued': unixNow,
          ...GroupMachine(unknown.id, unknown.url, 'Cedar PC').toJson(),
        }),
        'signature': _proof(trusted.unlockKey, 'wrong body'),
      },
    ]);
    await app.group.sync(client);
    expect(app.machines, [same(machine)]);
    expect(device.verifications, 2);
    expect(machine.name, 'Orchard a');
    expect(machine.url, 'https://a.example.test');
    client.core.statements.add(
      _statement(trusted, {
        'type': 'machine',
        'issued': unixNow,
        ...GroupMachine(unknown.id, unknown.url, 'Cedar PC').toJson(),
      }),
    );
    await app.group.sync(client);
    expect(app.machineOf(unknown.id)!.url, unknown.url);
    expect(app.machineOf(unknown.id)!.deviceId, admittedId(app.group.current!.peer.publicKey));
  });

  test('core listings and admissions cannot pin this app’s own keys', () async {
    final machine = _machine('a'), client = api(machine);
    app.machines.add(machine);
    final signer = _peer('Phone'), stranger = _peer('Stranger');
    await _pin(app, signer);
    final own = app.group.current!.peer;
    client.core.rows = [stranger.toJson()];
    client.core.statements.add(
      _statement(signer, {
        'type': 'admit',
        'issued': unixNow,
        'expires': unixNow + admitSeconds,
        'devices': [own.toJson()],
      }),
    );
    await app.group.sync(client);
    expect(app.group.pins.keys, [signer.publicKey]);
  });

  test('the last seen time of a core has fractions of a second', () async {
    final machine = _machine('a'), client = api(machine), peer = _peer('Phone');
    app.machines.add(machine);
    client.core.rows = [{...peer.toJson(), 'seen': unixNow - 60.25}];
    await app.group.sync(client);
    expect(app.group.lastSeen[peer.publicKey], closeTo(unixNow - 60, 3));
  });

  test('older cores are detected and never rekeyed', () async {
    final machine = _machine('a'), client = api(machine)..core.legacy = true;
    app.machines.add(machine);
    await app.group.sync(client, rekey: true);
    expect(app.group.oldCore(machine), true);
    expect(machine.keyId, 'old');
    expect(client.core.rekeys, 0);
    expect(device.signed, isEmpty);
  });

  test('lost rekey reply is recovered with the new key before deleting the old one', () async {
    final machine = _machine('a'), client = api(machine)..core.loseRekey = true;
    app.machines.add(machine);
    final identity = await app.group.identity();
    await app.group.sync(client, rekey: true);
    expect(client.core.rekeys, 1);
    expect(client.core.signIns, [identity.alias, identity.alias]);
    expect(machine.deviceId, 'old-a');
    expect(machine.keyId, identity.alias);
    expect(device.deleted, ['old.session', 'old.unlock']);
    expect(await File.fromUri(dir.uri.resolve('app.json')).readAsString(), contains(identity.alias));
  });

  test('an offline machine gets ordered revocations before admits and a refusal does not stop relay', () async {
    final source = _machine('a'), target = _machine('b');
    final origin = api(source), offline = api(target)..core.online = false;
    app.machines.addAll([source, target]);
    final signer = _peer('Phone'), first = _peer('First'), second = _peer('Second'), third = _peer('Third');
    await _pin(app, signer);
    final now = unixNow;
    origin.core.statements.addAll([
      _statement(signer, {
        'type': 'machine',
        'issued': now,
        ...GroupMachine(source.id, source.url, source.name).toJson(),
      }),
      _statement(signer, {'type': 'revoke', 'issued': now, 'public_keys': first.keys}),
      _statement(signer, {
        'type': 'admit',
        'issued': now,
        'expires': now + admitSeconds,
        'devices': [third.toJson()],
      }),
      _statement(signer, {'type': 'revoke', 'issued': now - 1, 'public_keys': second.keys}),
    ]);
    await app.group.sync(origin);
    await app.group.sync(offline);
    expect(offline.core.attempts, isEmpty);
    offline.core
      ..online = true
      ..rejectAdmit = true;
    await app.group.sync(offline);
    expect(offline.core.attempts, ['revoke ${now - 1}', 'revoke $now', 'admit', 'machine']);
    final kept = List.of(offline.core.attempts);
    await app.group.sync(offline);
    expect(offline.core.attempts, kept);
  });

  test('existing machines keep their names, colours, keys and settings when joining', () async {
    final local = _machine('a')
      ..color = 'rose'
      ..wakeRelay = 'relay';
    app.machines.add(local);
    app.prefs.terminal = 18;
    final identity = await app.group.identity(), approver = _peer('Phone'), link = _link(local);
    final remote = _machine('a')..name = 'Other label';
    await app.group.acceptReply(link, _reply(link, identity.peer, approver, [remote]), identity);
    expect(app.machines.single, same(local));
    expect(local.name, 'Orchard a');
    expect(local.color, 'rose');
    expect(local.wakeRelay, 'relay');
    expect(local.keyId, 'old');
    expect(app.prefs.terminal, 18);
    expect(app.group.pins.values.single.publicKey, approver.publicKey);
  });

  test('a valid self revoke marks the affected machine and rotates before the next join', () async {
    final identity = await app.group.identity();
    final machine = _machine('a', key: identity.alias), client = api(machine);
    app.machines.add(machine);
    final signer = _peer('Phone');
    await _pin(app, signer);
    client.core.statements.add(
      _statement(signer, {'type': 'revoke', 'issued': unixNow, 'public_keys': identity.peer.keys}),
    );
    await app.group.sync(client);
    expect(app.group.removed(machine), true);
    expect((await app.group.identity()).alias, isNot(identity.alias));
    expect(device.deleted, isEmpty);
  });

  test('one Android approval signs once for multiple identity machines', () async {
    final identity = await app.group.identity();
    app.machines.addAll([_machine('a', key: identity.alias), _machine('b', key: identity.alias)]);
    final recipient = _peer('PC'), link = JoinLink(_secret, peer: recipient);
    for (final machine in app.machines) {
      app.liveOf(machine).api.unlocked.value = false;
    }
    await app.group.approve(link, recipient);
    expect(device.signed.where((s) => s.$3 != null), hasLength(1));
    for (final core in cores.values) {
      final reply = link.open('reply', core.replies.single);
      expect(reply['machines'], hasLength(2));
      expect(core.attempts.where((type) => type == 'admit'), hasLength(1));
    }
  });

  test('an Android approval can rekey one legacy machine with one extra unlock', () async {
    final first = _machine('a', key: 'legacy-a'), second = _machine('b', key: 'legacy-b');
    app.machines.addAll([first, second]);
    for (final machine in app.machines) {
      app.liveOf(machine).api.unlocked.value = false;
    }
    final recipient = _peer('PC'), link = JoinLink(_secret, peer: recipient);
    await app.group.approve(link, recipient);
    expect(device.signed.where((s) => s.$3 != null), hasLength(2));
    expect(cores[first.id]!.rekeys, 1);
    expect(cores[second.id]!.rekeys, 0);
    expect(link.open('reply', cores[first.id]!.replies.single)['machines'], hasLength(1));
    expect(app.group.waitingFor(recipient.publicKey), [same(second)]);
  });

  testWidgets('refusals use three separated sign-ins and a manual retry can recover', (tester) async {
    final state = AppState(device, NoFile(), '', connect: (machine, _) => api(machine));
    state.setActive(false);
    addTearDown(state.dispose);
    final identity = await state.group.identity();
    final machine = _machine('a', key: identity.alias);
    state.machines.add(machine);
    final client = state.liveOf(machine).api as _GroupApi;
    client.core.alias = 'another-key';
    state.group.lost(client);
    state.group.lost(client);
    await tester.pump(Duration.zero);
    expect(client.core.signIns, [identity.alias]);
    await tester.pump(const Duration(seconds: 9));
    expect(state.group.removed(machine), false);
    await tester.pump(const Duration(seconds: 1));
    expect(client.core.signIns, [identity.alias, identity.alias]);
    await tester.pump(const Duration(seconds: 9));
    expect(state.group.removed(machine), false);
    await tester.pump(const Duration(seconds: 1));
    expect(state.group.refused(machine), true);
    expect(client.core.signIns, List.filled(3, identity.alias));
    expect(state.group.current, same(identity));
    final replacement = await state.group.identity(machineId: machine.id);
    expect(replacement.alias, isNot(identity.alias));
    client.core.alias = identity.alias;
    await state.group.retry(machine);
    expect(state.group.removed(machine), false);
    expect(state.liveOf(machine).problem, isNull);
  });

  testWidgets('a transient refusal recovers before a machine can be marked removed', (tester) async {
    final state = AppState(device, NoFile(), '', connect: (machine, _) => api(machine));
    state.setActive(false);
    addTearDown(state.dispose);
    final machine = _machine('a');
    state.machines.add(machine);
    final client = api(machine)..core.alias = 'another-key';
    state.group.lost(client);
    await tester.pump(Duration.zero);
    client.core.alias = machine.keyId;
    await tester.pump(const Duration(seconds: 30));
    expect(client.core.signIns, [machine.keyId, machine.keyId]);
    expect(state.group.removed(machine), false);
    expect(state.group.current, isNull);
  });

  testWidgets('rekey recovery keeps both aliases after an ambiguous refusal', (tester) async {
    final state = AppState(device, NoFile(), '', connect: (machine, _) => api(machine));
    state.setActive(false);
    addTearDown(state.dispose);
    final identity = await state.group.identity();
    final machine = _machine('a'), client = api(machine);
    state.machines.add(machine);
    client.core
      ..loseRekey = true
      ..refuseBothAfterRekey = true;
    await state.group.sync(client, rekey: true);
    expect(client.core.signIns, [identity.alias, 'old']);
    expect(state.group.removed(machine), false);
    client.core.alias = 'old';
    await tester.pump(Duration.zero);
    expect(client.core.signIns, [identity.alias, 'old', identity.alias, 'old']);
    expect(state.group.removed(machine), false);
    expect(device.deleted, isEmpty);
  });

  test('group polling is throttled and an explicit refresh bypasses the throttle', () async {
    final machine = _machine('a'), client = api(machine);
    app.machines.add(machine);
    app.group.connected(client);
    await app.group.saved;
    app.group.connected(client);
    await app.group.saved;
    expect(client.calls.where((c) => c.$2 == '/group'), hasLength(1));
    app.group.connected(client, fresh: true);
    await app.group.saved;
    expect(client.calls.where((c) => c.$2 == '/group'), hasLength(2));
  });

  test('startup retries saved refusals, including marks written by older apps', () async {
    final machine = _machine('a');
    app.machines.add(machine);
    await File.fromUri(dir.uri.resolve('group.json')).writeAsString(
      jsonEncode({
        'removed': {machine.id: machine.keyId},
        'rotate': true,
      }),
    );
    await app.group.load();
    expect(app.group.refused(machine), true);
    await app.initRuntime(active: false);
    await app.group.saved;
    expect(app.group.removed(machine), false);
    expect(cores[machine.id]!.signIns, [machine.keyId]);
  });

  test('one revoke includes selected old keys and excludes other pins and this device', () async {
    final identity = await app.group.identity();
    final machine = _machine('a', key: identity.alias), client = api(machine);
    app.machines.add(machine);
    final phone = _peer('Phone'), other = _peer('Other'), selected = _peer('Old A'), excluded = _peer('Old B');
    await _pin(app, phone);
    await _pin(app, other);
    client.core.rows = [
      {'id': 'older-a', ...selected.toJson(), 'name': phone.name},
      {'id': 'older-b', ...excluded.toJson(), 'name': phone.name},
      {'id': 'other-pin', ...other.toJson(), 'name': phone.name},
      {'id': 'self', ...identity.peer.toJson(), 'name': phone.name},
      {'id': 'current-phone', ...phone.toJson()},
    ];
    await app.group.sync(client);
    final older = await app.group.olderPairings(phone);
    expect(older.map((entry) => entry.peer.publicKey), [selected.publicKey, excluded.publicKey]);
    await app.group.removePeer(
      phone,
      older: [older.first, (machine: machine, peer: GroupPeer(phone.name, other.publicKey, other.unlockKey))],
    );
    final body = jsonDecode(client.core.statements.single['body'] as String) as Json;
    expect(body['public_keys'], unorderedEquals([...phone.keys, ...selected.keys]));
    expect(app.group.pins, contains(other.publicKey));
  });

  testWidgets('a slow peer does not hold approval past its probe budget', (tester) async {
    final state = AppState(device, NoFile(), '', connect: (machine, _) => api(machine));
    state.setActive(false);
    addTearDown(state.dispose);
    final identity = await state.group.identity();
    final fast = _machine('a', key: identity.alias), slow = _machine('b', key: identity.alias);
    state.machines.addAll([fast, slow]);
    await state.group.sync(state.liveOf(slow).api);
    final blocked = cores[slow.id]!.groupGate = Completer<void>();
    final recipient = _peer('Phone'), link = JoinLink(_secret, peer: recipient);
    final approval = state.group.approve(link, recipient);
    await tester.pump();
    expect(cores[fast.id]!.replies, isEmpty);
    await tester.pump(const Duration(seconds: 4));
    await approval;
    final reply = link.open('reply', cores[fast.id]!.replies.single);
    expect(groupRows(reply['machines']).singleWhere((row) => row['machine_id'] == slow.id)['waiting'], true);
    expect(blocked.isCompleted, false);
    blocked.complete();
    await tester.pump();
  });
}
