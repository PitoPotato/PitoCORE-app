// Opt-in on Linux. PITOCORE_GROUP_FILE names a JSON array of two or three objects with
// "origin" and "pairing_link". Use throwaway cores and fresh links granting terminal permission.
// Approve each initial pairing on its core. PITOCORE_GROUP_OPENSSL is the OpenSSL executable.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:pitocore/core/api.dart';
import 'package:pitocore/core/app_state.dart';
import 'package:pitocore/core/device.dart';
import 'package:pitocore/core/group_protocol.dart';
import 'package:pitocore/core/pairing.dart';

import 'fakes.dart' show FakeDevice;

/// Only message and signature files are needed by the CLI. Private keys stay in memory.
class _MemoryDevice extends FakeDevice {
  _MemoryDevice(this.executable, this.folder, this.name) {
    asks = false;
  }

  final String executable, name;
  final Directory folder;
  final _private = <String, List<int>>{};
  final _public = <String, String>{};

  Future<List<int>?> _run(List<String> args, [List<int> input = const []]) async {
    final process = await Process.start(executable, args, runInShell: false);
    final stdout = process.stdout.expand((chunk) => chunk).toList();
    final stderr = process.stderr.drain<void>();
    try {
      process.stdin.add(input);
      await process.stdin.close();
      final code = await process.exitCode.timeout(const Duration(seconds: 10));
      await stderr;
      final bytes = await stdout;
      return code == 0 ? bytes : null;
    } on TimeoutException {
      process.kill();
      rethrow;
    }
  }

  @override
  Future<({String cache, String dir, String name})> info() async => (cache: folder.path, dir: folder.path, name: name);

  @override
  Future<String> createKey(String name, {required bool guarded}) async {
    final key = await _run(['ecparam', '-name', 'prime256v1', '-genkey', '-noout']);
    if (key == null) throw StateError('OpenSSL could not create a P-256 key');
    final point = await _run(['pkey', '-pubout', '-outform', 'DER'], key);
    if (point == null) throw StateError('OpenSSL could not export a public key');
    _private[name] = key;
    return _public[name] = base64.encode(point);
  }

  @override
  Future<String?> publicKey(String name) async => _public[name];

  @override
  Future<void> deleteKey(String name) async {
    _private.remove(name);
    _public.remove(name);
  }

  @override
  Future<String> sign(String name, String message, {String? reason}) async {
    final dir = await folder.createTemp('sign-');
    try {
      final data = await File.fromUri(dir.uri.resolve('message')).writeAsString(message);
      final proof = await _run(['dgst', '-sha256', '-sign', '/dev/stdin', data.path], _private[name]!);
      if (proof == null) throw StateError('OpenSSL could not sign a message');
      return base64.encode(proof);
    } finally {
      await dir.delete(recursive: true);
    }
  }

  @override
  Future<bool> verifyRelease(Uint8List point, Uint8List data, Uint8List signature) async {
    final dir = await folder.createTemp('verify-');
    try {
      final message = await File.fromUri(dir.uri.resolve('message')).writeAsBytes(data);
      final proof = await File.fromUri(dir.uri.resolve('signature')).writeAsBytes(signatureDer(signature));
      final pem = '-----BEGIN PUBLIC KEY-----\n${base64.encode(publicKeyDer(point))}\n-----END PUBLIC KEY-----\n';
      return await _run([
            'dgst',
            '-sha256',
            '-verify',
            '/dev/stdin',
            '-signature',
            proof.path,
            message.path,
          ], utf8.encode(pem)) !=
          null;
    } finally {
      await dir.delete(recursive: true);
    }
  }
}

void main() {
  final source = Platform.environment['PITOCORE_GROUP_FILE'];
  test(
    'both joins and a signed removal work on real cores',
    () async {
      final executable = Platform.environment['PITOCORE_GROUP_OPENSSL'];
      if (executable == null || executable.isEmpty) {
        throw StateError('Set PITOCORE_GROUP_OPENSSL to the OpenSSL executable');
      }
      final entries = jsonDecode(await File(source!).readAsString()) as List;
      expect(entries.length, inInclusiveRange(2, 3));
      final links = <PairLink>[];
      for (final entry in entries.cast<Json>()) {
        final link = PairLink.parse(entry['pairing_link'] as String);
        if (groupOrigin(entry['origin']) != link.url) {
          throw StateError('The fixture origin does not match its pairing link');
        }
        links.add(link);
      }
      expect(links.map((link) => link.machineId).toSet(), hasLength(entries.length));

      final folder = await Directory.systemTemp.createTemp('pitocore-group-live-');
      final apps = <AppState>[];
      addTearDown(() async {
        for (final app in apps) {
          await app.saved;
          app.dispose();
        }
        await folder.delete(recursive: true);
      });
      Future<AppState> makeApp(String name) async {
        final dir = await folder.createTemp('device-');
        final app = AppState(_MemoryDevice(executable, dir, name), File.fromUri(dir.uri.resolve('app.json')), dir.path);
        app.setActive(false);
        apps.add(app);
        return app;
      }

      final owner = await makeApp('Group test owner');
      final ownerIdentity = await owner.group.identity();
      for (final link in links) {
        final peer = ownerIdentity.peer;
        final pairing = Pairing(
          link,
          owner.device,
          identity: (alias: ownerIdentity.alias, publicKey: peer.publicKey, unlockKey: peer.unlockKey),
        );
        try {
          await pairing.claim();
          final machine = await pairing.approved().timeout(const Duration(minutes: 5));
          if (machine == null) throw StateError('Approve the test pairing on its core');
          await owner.add(machine);
          final api = owner.liveOf(machine).api;
          await owner.group.sync(api);
          expect(api.can('terminal'), isTrue);
        } finally {
          await pairing.close();
        }
      }

      final first = await makeApp('Group test A'), second = await makeApp('Group test B');
      final a = await first.group.identity(), b = await second.group.identity();
      final mailbox = owner.liveOf(owner.machines.first).api;
      final invite = await owner.group.openMailbox(mailbox);
      await joinRequest(
        invite.url!,
        'POST',
        invite.path,
        body: invite.seal('request', {...a.peer.toJson(), 'url': invite.url, 'machine_id': invite.machine}),
      );
      final request = (await joinRequest(invite.url!, 'GET', invite.path))!['request'];
      await owner.group.approve(invite, GroupPeer.read(invite.open('request', request))!, mailbox: mailbox);
      final aReply = (await joinRequest(invite.url!, 'GET', invite.path))!['reply'];
      expect(await first.group.acceptReply(invite, aReply, a), hasLength(links.length));

      final scanned = JoinLink.parse(JoinLink(joinSecret(), peer: b.peer).text, scanned: true);
      await owner.group.approve(scanned, scanned.peer!);
      for (final link in links) {
        final reply = (await joinRequest(link.url, 'GET', scanned.path))!['reply'];
        expect(await second.group.acceptReply(scanned, reply, b), hasLength(links.length));
      }

      for (final app in [first, second]) {
        for (final machine in app.machines) {
          final api = app.liveOf(machine).api;
          await api.signIn();
          await app.group.sync(api);
          expect(api.can('terminal'), isTrue);
        }
      }
      expect(first.group.pins, contains(b.peer.publicKey));
      await owner.group.removePeer(b.peer);
      for (final machine in second.machines) {
        await expectLater(
          second.liveOf(machine).api.signIn(),
          throwsA(isA<ApiError>().having((error) => error.code, 'code', 'sign_in_failed')),
        );
      }
      for (final machine in first.machines) {
        final api = first.liveOf(machine).api;
        await first.group.sync(api);
        await api.signIn();
      }
      expect(first.group.pins, isNot(contains(b.peer.publicKey)));
    },
    timeout: const Timeout(Duration(minutes: 16)),
    skip: source == null ? 'PITOCORE_GROUP_FILE is not set' : false,
  );
}
